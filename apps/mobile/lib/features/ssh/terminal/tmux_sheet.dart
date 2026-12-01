import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../shared/components.dart';
import 'sheet_body.dart';
import '../domain/endpoint.dart';
import '../engine/ssh_sessions.dart';
import '../engine/tmux.dart';
import 'connect.dart';

/// tmux sessions on the host of [terminal], over its existing connection.
/// Attaching opens a new tab (a new connection for the saved host), so the
/// current shell is left alone and no keystrokes are typed for the user.
Future<void> showTmuxSheet(BuildContext context, LiveTerminal terminal) => showTmuxSheetOn(
      context,
      exec: terminal.controller.exec,
      endpoint: terminal.endpoint,
      hostId: terminal.hostId,
      attachedTo: terminal.tmuxSession,
      fromTerminal: true,
    );

/// [exec] runs on an open connection (a terminal's, or a short one opened
/// from the host page). [attachedTo]: the session the calling tab shows.
Future<void> showTmuxSheetOn(BuildContext context, {required Exec exec, required HostEndpoint endpoint, String? hostId, String? attachedTo, bool fromTerminal = false}) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => TmuxSheet(exec: exec, endpoint: endpoint, hostId: hostId, attachedTo: attachedTo, fromTerminal: fromTerminal),
    );

class TmuxSheet extends ConsumerStatefulWidget {
  const TmuxSheet({super.key, required this.exec, required this.endpoint, this.hostId, this.attachedTo, this.fromTerminal = false});
  final Exec exec;
  final HostEndpoint endpoint;
  final String? hostId;
  final String? attachedTo;
  /// Opened from inside a terminal page (which attach then replaces).
  final bool fromTerminal;
  @override
  ConsumerState<TmuxSheet> createState() => _TmuxSheetState();
}

class _TmuxSheetState extends ConsumerState<TmuxSheet> {
  late final tmux = TmuxClient(widget.exec);
  final name = TextEditingController(text: TmuxName.suggest());
  TmuxProbe? probe;
  List<TmuxSession>? sessions;
  String? error;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => (busy = true, error = null));
    try {
      probe ??= await tmux.probe();
      if (probe is TmuxReady) sessions = await tmux.list();
    } on TmuxError catch (e) {
      error = e.message;
    } on StateError {
      error = 'This terminal is no longer connected.';
    } catch (_) {
      error = 'The host did not answer. Check the connection and try again.';
    }
    if (mounted) setState(() => busy = false);
  }

  bool get canAttach => widget.hostId != null;

  Future<void> _attach(TmuxSession s) async {
    final hostId = widget.hostId;
    if (hostId == null) return;
    if (s.attached > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Already attached elsewhere'),
          content: Text('"${s.name}" is open on ${s.attached} other ${s.attached == 1 ? 'screen' : 'screens'} (another phone or a PC terminal). Whatever you type will reach the same programs, and the window may resize for everyone.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Attach anyway')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => busy = true);
    // Same id, name and creation time as listed, or nothing: a session
    // recreated under the same name is a different session.
    final still = await tmux.confirm(s).catchError((_) => null);
    if (!mounted) return;
    if (still == null) {
      setState(() => (busy = false, error = '"${s.name}" ended or was replaced. The list is refreshed.'));
      await _load();
      return;
    }
    final host = (await ref.read(hostStoreProvider).all()).where((h) => h.id == hostId).firstOrNull;
    if (!mounted) return;
    if (host == null) {
      setState(() => (busy = false, error = 'This host is no longer saved.'));
      return;
    }
    final nav = Navigator.of(context, rootNavigator: true);
    Navigator.of(context).pop(); // the sheet
    if (widget.fromTerminal) Navigator.of(context).pop(); // the terminal page; the new tab opens on top
    await connectHost(nav.context, host, tmuxSession: still.name, tmuxCreated: still.created);
  }

  Future<void> _create({required bool attach}) async {
    final n = name.text.trim();
    if (!TmuxName.valid(n)) {
      setState(() => error = 'Use 1–32 letters, digits, - or _.');
      return;
    }
    setState(() => (busy = true, error = null));
    try {
      await tmux.create(n);
      sessions = await tmux.list();
      name.text = TmuxName.suggest();
    } on TmuxError catch (e) {
      error = e.message;
    } catch (_) {
      error = 'The host did not answer.';
    }
    if (!mounted) return;
    setState(() => busy = false);
    final made = sessions?.where((s) => s.name == n).firstOrNull;
    if (attach && made != null && canAttach) await _attach(made);
  }

  Future<void> _kill(TmuxSession s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('End "${s.name}"?'),
        content: Text('This stops everything running in it (${s.windows} ${s.windows == 1 ? 'window' : 'windows'}${s.attached > 0 ? ', open on ${s.attached} ${s.attached == 1 ? 'screen' : 'screens'}' : ''}), including any AI agent or build. It cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error), onPressed: () => Navigator.pop(context, true), child: const Text('End session')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => (busy = true, error = null));
    try {
      final still = await tmux.confirm(s);
      if (still == null) {
        error = '"${s.name}" had already ended or was replaced.';
      } else {
        await tmux.kill(still);
        // Ended on purpose: no longer offered under Resume tmux.
        if (widget.hostId case final h?) {
          // Read before awaiting: the sheet may close meanwhile.
          final store = ref.read(sshRecentTmuxStoreProvider), version = ref.read(sshDataVersionProvider.notifier);
          await store.forget(h, still.name);
          version.state++;
        }
        // Ending the session this tab is attached to also ends this tab's
        // connection: nothing left to list here.
        if (widget.attachedTo == still.name) {
          if (mounted) Navigator.of(context).pop();
          return;
        }
      }
      sessions = await tmux.list();
    } on TmuxError catch (e) {
      error = e.message;
    } on StateError {
      error = 'This terminal is no longer connected.';
    } catch (_) {
      error = 'The host did not answer.';
    }
    if (mounted) setState(() => busy = false);
  }

  String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} d ago';
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final p = probe;
    return SheetBody(
      children: [
        Row(children: [
          Expanded(child: Text('tmux sessions', style: t.titleLarge)),
          if (busy) const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) else IconButton(tooltip: 'Refresh', onPressed: _load, icon: const Icon(Icons.refresh_rounded)),
        ]),
        Text('${widget.endpoint.canonical}${p is TmuxReady ? ' · tmux ${p.version}' : ''}', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
        const SizedBox(height: Gap.md),
        if (error != null) Padding(padding: const EdgeInsets.only(bottom: Gap.md), child: Text(error!, style: t.bodyMedium?.copyWith(color: c.error))),
        if (p is TmuxMissing)
          Panel(color: c.surfaceContainerHigh, child: Text('tmux is not installed on this host. Pygg Sync never installs software for you; install it with the host\'s package manager if you want sessions that survive disconnects.', style: t.bodyMedium))
        else if (p is TmuxReady) ...[
          if (sessions?.isEmpty ?? false) Panel(color: c.surfaceContainerHigh, child: Text('No tmux sessions on this host yet.', style: t.bodyMedium)),
          for (final s in sessions ?? const <TmuxSession>[])
            Panel(
              color: c.surfaceContainerHigh,
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.sm, Gap.xs, Gap.sm),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(s.name, style: t.titleSmall?.copyWith(fontFamily: 'JetBrainsMono')),
                    Text(
                      [
                        '${s.windows} ${s.windows == 1 ? 'window' : 'windows'}',
                        if (s.attached > 0) 'open on ${s.attached}',
                        'started ${_ago(s.created)}',
                      ].join(' · '),
                      style: t.bodySmall?.copyWith(color: s.attached > 0 ? c.tertiary : c.onSurfaceVariant),
                    ),
                    if (!s.manageable) Text('Name uses characters this app does not put into commands; manage it from a shell.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
                  ]),
                ),
                if (s.manageable) ...[
                  FilledButton.tonal(onPressed: busy || !canAttach ? null : () => _attach(s), child: const Text('Attach')),
                  // Ending a session is not next to Attach: it sits behind
                  // its own menu and still asks first.
                  PopupMenuButton<String>(
                    tooltip: 'More for ${s.name}',
                    enabled: !busy,
                    onSelected: (_) => _kill(s),
                    itemBuilder: (_) => [
                      PopupMenuItem(value: 'end', child: ListTile(leading: Icon(Icons.stop_circle_outlined, color: c.error), title: Text('End session…', style: TextStyle(color: c.error)), subtitle: const Text('Stops its programs'))),
                    ],
                  ),
                ],
              ]),
            ),
          if (!canAttach) Padding(padding: const EdgeInsets.only(bottom: Gap.sm), child: Text('Attach needs a saved host (it opens a second connection). Save this host to attach from here.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant))),
          const SizedBox(height: Gap.sm),
          Text('New session', style: t.labelMedium?.copyWith(color: c.onSurfaceVariant)),
          const SizedBox(height: Gap.xs),
          TextField(
            controller: name,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontFamily: 'JetBrainsMono'),
            decoration: const InputDecoration(helperText: 'Letters, digits, - and _ (up to 32)'),
            // The keyboard's action key creates it (and attaches when it can),
            // so the buttons below the field are not needed while typing.
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => busy ? null : _create(attach: canAttach),
          ),
          const SizedBox(height: Gap.sm),
          Row(children: [
            Expanded(child: OutlinedButton(onPressed: busy ? null : () => _create(attach: false), child: const Text('Create'))),
            const SizedBox(width: Gap.sm),
            Expanded(child: FilledButton(onPressed: busy || !canAttach ? null : () => _create(attach: true), child: const Text('Create and attach'))),
          ]),
          const SizedBox(height: Gap.md),
          Text('Closing a tmux tab detaches: programs keep running on the host. They do not survive a host reboot.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
        ],
      ],
    );
  }
}
