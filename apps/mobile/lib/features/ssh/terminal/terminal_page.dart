import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:xterm/xterm.dart';
import '../domain/endpoint.dart';
import '../domain/known_host.dart';
import '../engine/host_key_verifier.dart';
import '../engine/ssh_sessions.dart';
import '../engine/ssh_transport.dart';
import '../engine/terminal_session_controller.dart';
import '../sftp/sftp_page.dart';
import 'connect.dart';
import 'connection_banner.dart';
import 'tmux_sheet.dart';
import 'tab_status.dart';

/// Fullscreen terminal. Shows one of the open terminals in [SshSessions];
/// leaving the page keeps the connection, "Close terminal" ends it.
class TerminalPage extends ConsumerStatefulWidget {
  const TerminalPage({super.key, required this.terminalId});
  final String terminalId;
  @override
  ConsumerState<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends ConsumerState<TerminalPage> {
  final focus = FocusNode();
  final termController = TerminalController();
  late String current = widget.terminalId;
  bool _leaving = false;
  TerminalPhase? _lastPhase;

  @override
  void dispose() {
    focus.dispose();
    termController.dispose();
    super.dispose();
  }

  Future<bool> _confirmPaste(String text) async {
    final lines = text.split(RegExp(r'\r\n|\r|\n'));
    final preview = lines.take(8).join('\n');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Paste ${lines.length} lines?'),
        content: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            const Text('Each line may run as a command on the host. Nothing is sent until you confirm, and no Enter is added at the end.'),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Text(lines.length > 8 ? '$preview\n…' : preview, style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12)),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Paste')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _pasteFromClipboard(TerminalSessionController s) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null) await s.paste(text);
    focus.requestFocus();
  }

  Future<void> _copySelection(TerminalSessionController s) async {
    final sel = termController.selection;
    if (sel == null) return;
    final text = s.terminal.buffer.getText(sel);
    await Clipboard.setData(ClipboardData(text: text));
    termController.clearSelection();
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied')));
  }

  Future<void> _closeTab(LiveTerminal t) async {
    // Closing a live plain shell ends it and whatever runs in it: ask first.
    // A tmux tab only detaches, so it closes at once.
    if (t.tmuxSession == null && t.controller.phase == TerminalPhase.connected) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Close this shell?'),
          content: const Text('The shell and anything still running in it will stop on the host. To keep programs running after you leave, start them in tmux (⋮ › tmux sessions).'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Close tab')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final sessions = ref.read(sshSessionsProvider);
    final rest = sessions.all.where((x) => x.id != t.id).toList();
    // With no tab left, build() leaves the page (once); otherwise show the
    // most recent other tab.
    if (rest.isNotEmpty) setState(() => current = rest.last.id);
    sessions.close(t.id);
  }

  /// Explicit reconnect for a saved host: a new connection in a new tab;
  /// nothing typed before is resent.
  Future<void> _reconnect(LiveTerminal t) async {
    final hostId = t.hostId;
    if (hostId == null) return;
    final host = (await ref.read(hostStoreProvider).all()).where((h) => h.id == hostId).firstOrNull;
    if (host == null || !mounted) return;
    ref.read(sshSessionsProvider).close(t.id);
    final nav = Navigator.of(context);
    nav.pop();
    if (nav.mounted) await connectHost(nav.context, host);
  }

  void _switcher() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => Consumer(builder: (context, ref, _) {
        final all = ref.watch(sshSessionsProvider).all;
        return SafeArea(
          child: ListView(shrinkWrap: true, children: [
            Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 8), child: Text('Open terminals', style: Theme.of(context).textTheme.titleMedium)),
            for (final t in all)
              ListTile(
                selected: t.id == current,
                leading: Icon(Icons.terminal_rounded, color: tabStatus(t.controller).color),
                title: Text(t.title),
                subtitle: Text('${tabStatus(t.controller).label} · ${t.endpoint.canonical}', maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () {
                  Navigator.pop(context);
                  setState(() => current = t.id);
                },
              ),
          ]),
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sessions = ref.watch(sshSessionsProvider);
    final t = sessions.byId(current) ?? (sessions.all.isEmpty ? null : sessions.all.last);
    if (t == null) {
      if (!_leaving) {
        _leaving = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.of(context).maybePop();
        });
      }
      return const Scaffold(backgroundColor: Color(0xff1e1e1e));
    }
    final s = t.controller;
    s.confirmPaste = _confirmPaste;
    // One firm buzz when a connection is lost (not on every retry).
    final lostNow = (s.phase == TerminalPhase.reconnecting || s.phase == TerminalPhase.closed) && s.lostReason != null;
    if (lostNow && _lastPhase == TerminalPhase.connected) HapticFeedback.mediumImpact();
    _lastPhase = s.phase;
    final status = tabStatus(s);
    final isTmux = t.tmuxSession != null;
    final live = s.phase == TerminalPhase.connected || s.phase == TerminalPhase.connecting;
    final failed = s.phase == TerminalPhase.failed;
    return Scaffold(
      backgroundColor: TerminalThemes.defaultTheme.background,
      appBar: AppBar(
        toolbarHeight: 48,
        backgroundColor: const Color(0xff121212),
        foregroundColor: Colors.white,
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(t.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
          // Status in words first (the address is in the switcher).
          Semantics(
            liveRegion: true,
            child: Row(children: [
              Container(width: 8, height: 8, decoration: BoxDecoration(color: status.color, shape: BoxShape.circle)),
              const SizedBox(width: 6),
              Flexible(child: Text(status.label, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: Colors.white70))),
            ]),
          ),
        ]),
        actions: [
          IconButton(tooltip: 'Paste', onPressed: s.phase == TerminalPhase.connected ? () => _pasteFromClipboard(s) : null, icon: const Icon(Icons.content_paste_rounded, size: 20)),
          IconButton(
            tooltip: 'Open terminals',
            onPressed: _switcher,
            // The badge must not replace the button's name for TalkBack.
            icon: Semantics(
              label: sessions.all.length > 1 ? 'Open terminals, ${sessions.all.length}' : 'Open terminals',
              excludeSemantics: true,
              child: Badge(label: Text('${sessions.all.length}'), isLabelVisible: sessions.all.length > 1, child: const Icon(Icons.layers_rounded, size: 20)),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (v) {
              switch (v) {
                case 'copy':
                  _copySelection(s);
                case 'disconnect':
                  s.close();
                case 'reconnect':
                  s.canReconnect ? s.reconnectNow() : _reconnect(t);
                case 'again':
                  context.push('/ssh/quick');
                case 'close':
                  _closeTab(t);
                case 'tmux':
                  showTmuxSheet(context, t);
                case 'logs':
                  context.push('/ssh/host/${t.hostId}/logs');
                case 'files':
                  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SftpPage(title: '${t.title} · ${t.endpoint.canonical}', openFs: s.sftp, ledger: t.hostId == null ? null : ref.read(sshPartialLedgerProvider), owner: t.hostId == null ? null : 'host:${t.hostId}')));
              }
            },
            itemBuilder: (_) => [
              // Tools first, then the connection, then leaving.
              if (s.phase == TerminalPhase.connected) const PopupMenuItem(value: 'files', child: ListTile(leading: Icon(Icons.folder_open_rounded), title: Text('Files (SFTP)'))),
              if (s.phase == TerminalPhase.connected) const PopupMenuItem(value: 'tmux', child: ListTile(leading: Icon(Icons.view_quilt_rounded), title: Text('tmux sessions'))),
              // Logs can open their own connection, so they stay available
              // while this tab is down.
              if (t.hostId != null) const PopupMenuItem(value: 'logs', child: ListTile(leading: Icon(Icons.receipt_long_rounded), title: Text('Logs'))),
              PopupMenuItem(
                value: 'copy',
                enabled: termController.selection != null,
                child:
                    ListTile(leading: const Icon(Icons.copy_rounded), title: const Text('Copy selection'), subtitle: termController.selection == null ? const Text('Long-press text to select') : null),
              ),
              const PopupMenuDivider(),
              if (live)
                PopupMenuItem(
                    value: 'disconnect',
                    child: ListTile(
                        leading: const Icon(Icons.link_off_rounded),
                        title: Text(isTmux ? 'Detach · keep tab' : 'Disconnect · keep tab'),
                        subtitle: Text(isTmux ? 'tmux keeps running on the host' : 'The shell stops'))),
              if (!live && (s.canReconnect || t.hostId != null) && s.phase != TerminalPhase.reconnecting)
                PopupMenuItem(value: 'reconnect', child: ListTile(leading: const Icon(Icons.refresh_rounded), title: Text(isTmux ? 'Reconnect' : 'Reconnect · new shell'))),
              if (!live && !s.canReconnect && t.hostId == null) const PopupMenuItem(value: 'again', child: ListTile(leading: Icon(Icons.login_rounded), title: Text('Connect again…'))),
              PopupMenuItem(value: 'close', child: ListTile(leading: const Icon(Icons.close_rounded), title: Text(isTmux ? 'Detach · close tab' : 'Close tab'))),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: failed
            ? _Failure(error: s.error, verifier: s.verifier, endpoint: t.endpoint, onClose: () => _closeTab(t))
            : Column(children: [
                ConnectionBanner(
                  controller: s,
                  isTmux: isTmux,
                  onConnectAgain: t.hostId == null && !s.canReconnect ? () => context.push('/ssh/quick') : null,
                  onReconnect: t.hostId != null && !s.canReconnect ? () => _reconnect(t) : null,
                  onHistory: t.hostId == null ? null : () => context.push('/ssh/host/${t.hostId}/logs?tab=history'),
                ),
                Expanded(
                  child: TerminalView(
                    s.terminal,
                    key: ValueKey(t.id),
                    controller: termController,
                    focusNode: focus,
                    autofocus: true,
                    // Plain text so the IME can compose (Vietnamese Telex/
                    // VNI). visiblePassword made Gboard send raw letters
                    // ("tieeng") on the F-52A. xterm still turns
                    // autocorrect and suggestions off.
                    keyboardType: TextInputType.text,
                    textStyle: const TerminalStyle(fontFamily: 'JetBrainsMono', fontSize: 13),
                    padding: const EdgeInsets.all(4),
                    readOnly: s.phase != TerminalPhase.connected,
                  ),
                ),
                if (s.phase == TerminalPhase.connected) KeyBar(controller: s, onAfterKey: () => focus.requestFocus()),
              ]),
      ),
    );
  }
}

/// Extra keys a phone keyboard lacks. CTRL/ALT latch for the next key.
class KeyBar extends StatelessWidget {
  const KeyBar({super.key, required this.controller, this.onAfterKey});
  final TerminalSessionController controller;
  final VoidCallback? onAfterKey;

  @override
  Widget build(BuildContext context) {
    Widget k(String label, VoidCallback onTap, {bool on = false, String? semantics}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Semantics(
            button: true,
            toggled: on ? true : null,
            label: semantics ?? label,
            child: Material(
              color: on ? const Color(0xff3d6bd6) : const Color(0xff2a2a2a),
              // Latched CTRL/ALT: a white outline too, not colour alone.
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6), side: on ? const BorderSide(color: Colors.white, width: 1.5) : BorderSide.none),
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () {
                  HapticFeedback.selectionClick();
                  onTap();
                  onAfterKey?.call();
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: ExcludeSemantics(child: Text(label, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600))),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
    final c = controller;
    return Container(
      color: const Color(0xff161616),
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
      // The right edge fades: more keys scroll in.
      child: ShaderMask(
        shaderCallback: (r) => const LinearGradient(colors: [Colors.white, Colors.white, Colors.transparent], stops: [0, 0.9, 1]).createShader(r),
        blendMode: BlendMode.dstIn,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.only(right: 24),
          child: Row(children: [
            k('ESC', () => c.key(TerminalKey.escape)),
            k('CTRL', c.toggleCtrl, on: c.ctrl),
            k('ALT', c.toggleAlt, on: c.alt),
            k('TAB', () => c.key(TerminalKey.tab)),
            k('←', () => c.key(TerminalKey.arrowLeft), semantics: 'Left'),
            k('↑', () => c.key(TerminalKey.arrowUp), semantics: 'Up'),
            k('↓', () => c.key(TerminalKey.arrowDown), semantics: 'Down'),
            k('→', () => c.key(TerminalKey.arrowRight), semantics: 'Right'),
            k('|', () => c.text('|'), semantics: 'Pipe'),
            k('~', () => c.text('~'), semantics: 'Tilde'),
            k('/', () => c.text('/'), semantics: 'Slash'),
            k('-', () => c.text('-'), semantics: 'Dash'),
            k('HOME', () => c.key(TerminalKey.home)),
            k('END', () => c.key(TerminalKey.end)),
            k('PGUP', () => c.key(TerminalKey.pageUp), semantics: 'Page up'),
            k('PGDN', () => c.key(TerminalKey.pageDown), semantics: 'Page down'),
            for (var i = 1; i <= 12; i++) k('F$i', () => c.key(TerminalKey.values.byName('f$i'))),
          ]),
        ),
      ),
    );
  }
}

class _Failure extends StatelessWidget {
  const _Failure({required this.error, required this.verifier, required this.endpoint, this.onClose});
  final VoidCallback? onClose;
  final SshError? error;
  final HostKeyVerifier? verifier;
  final HostEndpoint endpoint;

  @override
  Widget build(BuildContext context) {
    final kind = error?.kind;
    final changed = kind == SshFailure.hostKeyChanged;
    final (title, body) = switch (kind) {
      SshFailure.hostKeyChanged => (
          'Host key changed — connection blocked',
          'The server at ${endpoint.canonical} presented a different key than the one you trusted. '
              'This can mean the server was reinstalled, or that someone is intercepting the connection. '
              'Nothing was sent: no password, no key.\n\n'
              'Check the key on the server itself (console or provider dashboard). '
              'Only if it is expected, forget the saved key in SSH › Known hosts and connect again.'
        ),
      SshFailure.hostKeyUnknownDeclined => ('Host key not trusted', 'You did not trust the key, so nothing was sent.'),
      SshFailure.hostKeyStoreDamaged => ('Saved host keys could not be read', 'Connecting is blocked until this is fixed. Nothing was sent.'),
      SshFailure.authRejected => ('Sign-in rejected', 'The server did not accept the username, password or key. It was not retried.'),
      SshFailure.badKey => ('Key could not be opened', 'Wrong passphrase, or a key format this app does not support yet.'),
      SshFailure.timeout => ('Timed out', 'The host did not answer in time. Check the address, port and your network or VPN.'),
      SshFailure.network => ('Cannot reach host', 'Check the address, port and your network or VPN.'),
      _ => ('Connection closed', 'The connection ended before the terminal was ready.'),
    };
    final color = changed ? Colors.redAccent : Colors.white70;
    return ListView(padding: const EdgeInsets.all(20), children: [
      Icon(changed ? Icons.gpp_bad_rounded : Icons.error_outline_rounded, color: color, size: 40),
      const SizedBox(height: 12),
      Text(title, style: TextStyle(color: color, fontSize: 18, fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      Text(body, style: const TextStyle(color: Colors.white70, height: 1.4)),
      if (changed && verifier?.seenFingerprint != null) ...[
        // Both keys, so they can be compared with what the server's console
        // or provider dashboard shows.
        FutureBuilder<KnownHost?>(
          future: verifier!.store.lookup(endpoint.canonical).then<KnownHost?>((k) => k, onError: (Object _) => null),
          builder: (context, snap) => snap.data == null
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Key you trusted (${_date(snap.data!.trustedAt)})', style: const TextStyle(color: Colors.white54, fontSize: 12)),
                    SelectableText('${snap.data!.keyType}\n${snap.data!.fingerprint}', style: const TextStyle(color: Colors.white70, fontFamily: 'JetBrainsMono', fontSize: 12)),
                  ]),
                ),
        ),
        const SizedBox(height: 16),
        const Text('Key presented now', style: TextStyle(color: Colors.white54, fontSize: 12)),
        SelectableText('${verifier!.seenType}\n${verifier!.seenFingerprint}', style: const TextStyle(color: Colors.white, fontFamily: 'JetBrainsMono', fontSize: 12)),
      ],
      if (onClose != null) ...[
        const SizedBox(height: 24),
        Align(alignment: Alignment.centerLeft, child: OutlinedButton.icon(onPressed: onClose, icon: const Icon(Icons.close_rounded), label: const Text('Close tab'))),
      ],
    ]);
  }

  static String _date(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }
}
