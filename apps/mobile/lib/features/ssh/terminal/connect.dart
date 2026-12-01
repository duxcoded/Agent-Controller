import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../data/host_store.dart';
import '../data/event_log.dart';
import '../data/partial_ledger.dart';
import '../data/recent_tmux.dart';
import '../data/known_hosts_store.dart';
import '../domain/endpoint.dart';
import '../domain/host.dart';
import '../engine/dartssh_transport.dart';
import '../engine/host_key_verifier.dart';
import '../engine/ssh_sessions.dart';
import '../engine/ssh_transport.dart';
import '../engine/terminal_session_controller.dart';
import '../engine/tmux.dart';
import 'terminal_page.dart';

final knownHostsStoreProvider = Provider<KnownHostsStore>((_) => const KnownHostsStore());
final hostStoreProvider = Provider<HostStore>((_) => const HostStore());
final credentialVaultProvider = Provider<CredentialVault>((_) => const CredentialVault());
/// [deadAfter]: how long without any reply before the connection is given
/// up. A tmux tab can afford to give up early (it reattaches and its
/// programs keep running); a plain shell cannot (closing it ends the shell),
/// so it waits longer for TCP to recover on its own.
typedef TransportFactory = SshTransport Function({Duration deadAfter});
final sshTransportFactoryProvider = Provider<TransportFactory>((_) => ({Duration deadAfter = const Duration(seconds: 25)}) => DartsshTransport(deadAfter: deadAfter));
const tmuxDeadAfter = Duration(seconds: 20);
const shellDeadAfter = Duration(seconds: 90);

/// Bumped whenever hosts/keys change so lists reload.
final sshDataVersionProvider = StateProvider<int>((_) => 0);
final sshEventLogProvider = Provider<EventLog>((_) => EventLog());
final sshPartialLedgerProvider = Provider<PartialLedger>((_) => PartialLedger());
final sshRecentTmuxStoreProvider = Provider<RecentTmuxStore>((_) => RecentTmuxStore());
final sshRecentTmuxProvider = FutureProvider<List<RecentTmux>>((ref) {
  ref.watch(sshDataVersionProvider);
  return ref.watch(sshRecentTmuxStoreProvider).all();
});
/// Bumped when history changes, so an open History tab reloads.
final sshEventsVersionProvider = StateProvider<int>((_) => 0);
final sshHostsProvider = FutureProvider<List<SshHost>>((ref) {
  ref.watch(sshDataVersionProvider);
  return ref.watch(hostStoreProvider).all();
});
/// Once per app run: finish or undo key imports a crash interrupted.
final sshVaultSweepProvider = FutureProvider<int>((ref) async {
  try {
    return await ref.watch(credentialVaultProvider).sweep();
  } catch (_) {
    return 0;
  }
});
final sshKeysProvider = FutureProvider<List<SshKeyInfo>>((ref) {
  ref.watch(sshDataVersionProvider);
  return ref.watch(credentialVaultProvider).keys();
});

/// Opens a terminal tab for [endpoint] with [auth] and shows it. The host key
/// prompt and every error appear on the terminal screen.
Future<void> openTerminal(BuildContext context, {required HostEndpoint endpoint, required SshAuth auth, required String title, String? hostId, String? tmuxSession, DateTime? tmuxCreated, Reauth? reauth}) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final sessions = ref.read(sshSessionsProvider);
  if (sessions.full) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Close a terminal first (limit ${sessions.limit}).')));
    return;
  }
  final navigator = Navigator.of(context, rootNavigator: true);
  // tmux tabs reattach by themselves; other saved-host tabs reconnect on
  // request in the same tab. Quick-connect tabs keep no way to sign in again.
  final factory = ref.read(sshTransportFactoryProvider);
  final deadAfter = tmuxSession != null ? tmuxDeadAfter : shellDeadAfter;
  final controller = TerminalSessionController(transportFactory: () => factory(deadAfter: deadAfter), reauth: reauth, autoReconnect: tmuxSession != null && reauth != null);
  final tab = sessions.add(title: title, endpoint: endpoint, controller: controller, hostId: hostId, tmuxSession: tmuxSession);
  final tabLabel = tmuxSession != null ? 'tmux $tmuxSession' : 'shell ${tab.id.substring(1)}';
  void record(SshEvent e) {
    if (hostId == null) return;
    ref.read(sshEventLogProvider).add(hostId, e.withTab(tabLabel)).then((_) => ref.read(sshEventsVersionProvider.notifier).state++);
    // Gone for good: no longer offered under Resume tmux.
    if (e.detail == 'tmux session gone' && tmuxSession != null) {
      ref.read(sshRecentTmuxStoreProvider).forget(hostId, tmuxSession).then((_) => ref.read(sshDataVersionProvider.notifier).state++);
    }
  }

  controller.onEvent = record;
  final verifier = HostKeyVerifier(
    endpoint: endpoint,
    store: ref.read(knownHostsStoreProvider),
    prompt: (ep, type, fp) async {
      final ok = navigator.mounted && await confirmNewHostKey(navigator.context, ep, type, fp);
      if (ok) record(SshEvent(DateTime.now(), SshEventKind.hostKeyTrusted, detail: '$type ${fp.substring(0, 20)}…'));
      return ok;
    },
  );
  navigator.push(MaterialPageRoute<void>(builder: (_) => TerminalPage(terminalId: tab.id)));
  await controller.connect(endpoint, auth, verifier, command: tmuxSession == null ? null : (tmuxCreated == null ? TmuxCommands.attach(tmuxSession) : TmuxCommands.attachSame(tmuxSession, tmuxCreated)));
  // Learn the session's identity once attached, so every later reattach
  // (and Resume) goes to this very session only.
  var created = tmuxCreated;
  for (var i = 0; i < 3 && tmuxSession != null && created == null && controller.phase == TerminalPhase.connected; i++) {
    if (i > 0) await Future<void>.delayed(const Duration(seconds: 1));
    try {
      final r = await controller.exec(TmuxCommands.createdOf(tmuxSession));
      final secs = int.tryParse(r.stdout.trim());
      if (r.ok && secs != null) {
        created = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
        controller.setCommand(TmuxCommands.attachSame(tmuxSession, created));
      }
    } catch (_) {}
  }
  if (hostId != null && controller.phase == TerminalPhase.connected) {
    final store = ref.read(hostStoreProvider);
    try {
      final h = (await store.all()).where((h) => h.id == hostId).firstOrNull;
      if (h != null) await store.save(h.copyWith(lastConnectedAt: DateTime.now()));
      // Remembered so it can be resumed in one tap if Android ends the app.
      // Only with a known identity: Resume must never attach a session
      // that was recreated under the same name.
      if (tmuxSession != null && created != null) await ref.read(sshRecentTmuxStoreProvider).touch(hostId, tmuxSession, created: created);
      ref.read(sshDataVersionProvider.notifier).state++;
    } catch (_) {}
  }
}

/// The sign-in for a saved host: from the vault, or asked now (what is typed
/// here is not saved). Null if the user cancels or the key is missing.
Future<SshAuth?> resolveAuth(BuildContext context, SshHost host) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final vault = ref.read(credentialVaultProvider);
  if (host.auth == HostAuth.password) {
    var pw = host.passwordSaved ? await vault.password(host.id) : null;
    if (pw == null) {
      if (!context.mounted) return null;
      pw = await askSecret(context, title: 'Password for ${host.subtitle}', label: 'Password');
    }
    return pw == null ? null : PasswordAuth(host.username, pw);
  }
  final keyId = host.keyId;
  final pem = keyId == null ? null : await vault.keyPem(keyId);
  if (pem == null) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('The key for this host is missing from the keychain. Edit the host to pick a key.')));
    return null;
  }
  final info = (await vault.keys()).where((k) => k.id == keyId).firstOrNull;
  String? pp;
  if (info?.encrypted ?? false) {
    pp = info!.passphraseSaved ? await vault.keyPassphrase(keyId!) : null;
    if (pp == null) {
      if (!context.mounted) return null;
      pp = await askSecret(context, title: 'Passphrase for key "${info.label}"', label: 'Passphrase');
      if (pp == null) return null;
    }
  }
  return PrivateKeyAuth(host.username, pem, passphrase: pp);
}

/// Connects to a saved host in a new terminal tab.
/// [tmuxSession]: attach to that tmux session (a validated name) instead of
/// opening a shell.
Future<void> connectHost(BuildContext context, SshHost host, {String? tmuxSession, DateTime? tmuxCreated}) async {
  final auth = await resolveAuth(context, host);
  if (auth == null || !context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final navigator = Navigator.of(context, rootNavigator: true);
  Future<SshAuth?> reauth({required bool interactive}) async {
    // Re-read the host: it may have been edited since.
    final fresh = (await container.read(hostStoreProvider).all()).where((h) => h.id == host.id).firstOrNull ?? host;
    if (!interactive) return savedAuth(container, fresh);
    if (!navigator.mounted) return null;
    return resolveAuth(navigator.context, fresh);
  }

  await openTerminal(context, endpoint: host.endpoint, auth: auth, title: tmuxSession == null ? host.title : '${host.title} · $tmuxSession', hostId: host.id, tmuxSession: tmuxSession, tmuxCreated: tmuxCreated, reauth: reauth);
}

/// A connection for tools (Files, tmux) without a terminal: signs in like
/// [connectHost] (host key checked first, may ask for a password) and shows
/// a progress dialog. The caller closes it. Null if cancelled or failed
/// (after saying why).
Future<SshTransport?> openToolConnection(BuildContext context, SshHost host) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final navigator = Navigator.of(context, rootNavigator: true);
  final messenger = ScaffoldMessenger.of(context);
  final auth = await resolveAuth(context, host);
  if (auth == null || !navigator.mounted) return null;
  final verifier = HostKeyVerifier(
    endpoint: host.endpoint,
    store: container.read(knownHostsStoreProvider),
    prompt: (ep, type, fp) => navigator.mounted ? confirmNewHostKey(navigator.context, ep, type, fp) : Future.value(false),
  );
  final transport = container.read(sshTransportFactoryProvider)();
  var spinner = true;
  showDialog<void>(
    context: navigator.context,
    barrierDismissible: false,
    builder: (_) => AlertDialog(content: Row(children: [const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)), const SizedBox(width: 16), Expanded(child: Text('Connecting to ${host.title}…'))])),
  ).whenComplete(() => spinner = false);
  try {
    await transport.connect(host.endpoint, auth, verifier);
    return transport;
  } on SshError catch (e) {
    transport.close();
    messenger.showSnackBar(SnackBar(content: Text(switch (e.kind) {
      SshFailure.hostKeyChanged => 'Blocked: this host presented a different key. Open a terminal for details.',
      SshFailure.authRejected => 'Sign-in rejected.',
      SshFailure.timeout || SshFailure.network => 'Cannot reach ${host.title}.',
      _ => 'Could not connect.',
    })));
    return null;
  } finally {
    if (spinner && navigator.mounted && navigator.canPop()) navigator.pop();
  }
}

/// Sign-in from the vault only, never asking: for automatic reconnects.
/// Null when a password or passphrase is not saved.
Future<SshAuth?> savedAuth(ProviderContainer container, SshHost host) async {
  final vault = container.read(credentialVaultProvider);
  if (host.auth == HostAuth.password) {
    final pw = host.passwordSaved ? await vault.password(host.id) : null;
    return pw == null ? null : PasswordAuth(host.username, pw);
  }
  final keyId = host.keyId;
  if (keyId == null) return null;
  final pem = await vault.keyPem(keyId);
  if (pem == null) return null;
  final info = (await vault.keys()).where((k) => k.id == keyId).firstOrNull;
  if (info == null) return null;
  String? pp;
  if (info.encrypted) {
    if (!info.passphraseSaved) return null;
    pp = await vault.keyPassphrase(keyId);
    if (pp == null) return null;
  }
  return PrivateKeyAuth(host.username, pem, passphrase: pp);
}

Future<String?> askSecret(BuildContext context, {required String title, required String label}) {
  final c = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title, style: Theme.of(context).textTheme.titleMedium),
      content: TextField(
        controller: c,
        autofocus: true,
        obscureText: true,
        enableSuggestions: false,
        autocorrect: false,
        decoration: InputDecoration(labelText: label),
        onSubmitted: (v) => Navigator.pop(context, v.isEmpty ? null : v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, c.text.isEmpty ? null : c.text), child: const Text('Connect')),
      ],
    ),
  ).whenComplete(c.dispose);
}

Future<bool> confirmNewHostKey(BuildContext context, HostEndpoint ep, String type, String fp) async {
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.fingerprint_rounded),
      title: const Text('New host key'),
      content: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('First connection to ${ep.canonical}. Nothing has been sent yet.'),
          const SizedBox(height: 12),
          SelectableText('$type\n$fp', style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12.5)),
          const SizedBox(height: 12),
          const Text(
            'Compare this with the key on the server, from a place you already trust '
            '(its console or your provider\'s dashboard):\n'
            'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub\n\n'
            'If they match, trust it. This phone will then refuse any other key for this host.',
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Trust and connect')),
      ],
    ),
  );
  return ok == true;
}
