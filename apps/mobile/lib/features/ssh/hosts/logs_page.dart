import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../shared/components.dart';
import '../data/event_log.dart';
import '../data/host_store.dart';
import '../domain/host.dart';
import '../domain/log_source.dart';
import '../engine/link_health.dart';
import '../engine/ssh_sessions.dart';
import '../engine/ssh_transport.dart';
import '../engine/terminal_session_controller.dart';
import '../terminal/connect.dart';
import '../terminal/sheet_body.dart';
import 'log_viewer_page.dart';
import 'error_panel.dart';

final _historyProvider = FutureProvider.family<List<SshEvent>, String>((ref, hostId) {
  ref.watch(sshEventsVersionProvider);
  return ref.watch(sshEventLogProvider).read(hostId);
});

/// Logs for one host: logs on the server, and this phone's history of
/// connections to it.
class LogsPage extends ConsumerWidget {
  const LogsPage({super.key, required this.hostId, this.initialTab = 0});
  final String hostId;
  final int initialTab;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final host = ref.watch(sshHostsProvider).valueOrNull?.where((h) => h.id == hostId).firstOrNull;
    return DefaultTabController(
      length: 2,
      initialIndex: initialTab,
      child: Scaffold(
        appBar: AppBar(
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Logs'),
            if (host != null) Text(host.title, style: Theme.of(context).textTheme.bodySmall),
          ]),
          bottom: const TabBar(tabs: [Tab(text: 'Server logs'), Tab(text: 'Connection history')]),
        ),
        body: host == null
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(children: [_ServerLogs(host: host), _History(host: host)]),
      ),
    );
  }
}

// ---------------------------------------------------------------- server logs

class _ServerLogs extends ConsumerWidget {
  const _ServerLogs({required this.host});
  final SshHost host;

  Future<void> _save(WidgetRef ref, List<LogSource> logs) async {
    final store = ref.read(hostStoreProvider);
    final fresh = (await store.all()).where((h) => h.id == host.id).firstOrNull ?? host;
    await store.save(fresh.copyWith(logs: logs));
    ref.read(sshDataVersionProvider.notifier).state++;
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, {LogSource? existing, LogKind? kind}) async {
    final s = await showModalBottomSheet<LogSource>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _SourceSheet(existing: existing, kind: kind),
    );
    if (s == null) return;
    final list = [...host.logs];
    final i = list.indexWhere((l) => l.id == s.id);
    i >= 0 ? list[i] = s : list.add(s);
    await _save(ref, list);
    // A new log is opened right away: that is why it was added.
    if (existing == null && context.mounted) await _open(context, ref, s);
  }

  Future<void> _remove(BuildContext context, WidgetRef ref, LogSource s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove "${s.title}"?'),
        content: const Text('Only the shortcut is removed. Nothing changes on the host.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) await _save(ref, host.logs.where((l) => l.id != s.id).toList());
  }

  /// Uses an open terminal's connection if there is one, else one of its
  /// own (closed when the viewer closes). After a drop: a tmux tab resumes
  /// by itself; the user can always ask for a fresh connection instead.
  Future<void> _open(BuildContext context, WidgetRef ref, LogSource s) async {
    final nav = Navigator.of(context, rootNavigator: true);
    // Prefer a tmux tab: it reconnects by itself, so following resumes.
    final tabs = ref.read(sshSessionsProvider).all.where((x) => x.hostId == host.id && x.controller.phase == TerminalPhase.connected).toList()
      ..sort((a, b) => (b.tmuxSession != null ? 1 : 0) - (a.tmuxSession != null ? 1 : 0));
    final tab = tabs.firstOrNull;
    final conn = ViewerConnection();
    if (tab != null) {
      conn.useTab(tab.controller);
    } else {
      final t = await openToolConnection(context, host);
      if (t == null) return;
      if (!nav.mounted) {
        t.close();
        return;
      }
      conn.useOwn(t);
    }
    Future<bool> reconnect() async {
      if (!context.mounted || conn.disposed) return false;
      final t = await openToolConnection(context, host);
      if (t == null) return false;
      // The viewer may have closed while the sign-in was open.
      return conn.useOwn(t);
    }

    await nav.push(MaterialPageRoute<void>(
      builder: (_) => LogViewerPage(
        source: s,
        hostTitle: host.title,
        open: conn.stream,
        resume: LogResume(up: conn.tabUp, reconnect: reconnect),
        link: conn.health,
        onDispose: conn.dispose,
      ),
    ));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    return ListView(padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.xxl), children: [
      Text('Follow a log on ${host.title} live. Read-only: the app only runs tail, journalctl or docker logs. Log lines are kept in memory only; your log shortcuts are saved on this phone.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
      const SizedBox(height: Gap.md),
      if (host.logs.isEmpty)
        const EmptyPanel(icon: Icons.receipt_long_outlined, title: 'No logs yet', message: 'Add one below: a file, the system journal, or a Docker container.')
      else
        Panel(
          padding: EdgeInsets.zero,
          child: Column(children: [
            for (final (i, s) in host.logs.indexed) ...[
              if (i > 0) const Divider(height: 1),
              ListTile(
                leading: Icon(switch (s.kind) { LogKind.file => Icons.description_outlined, LogKind.journal => Icons.dns_outlined, LogKind.docker => Icons.inventory_2_outlined }),
                title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(s.command(), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 11)),
                onTap: () => _open(context, ref, s),
                trailing: PopupMenuButton<String>(
                  tooltip: 'More for ${s.title}',
                  onSelected: (x) => x == 'edit' ? _edit(context, ref, existing: s) : _remove(context, ref, s),
                  itemBuilder: (_) => const [PopupMenuItem(value: 'edit', child: Text('Edit')), PopupMenuItem(value: 'remove', child: Text('Remove'))],
                ),
              ),
            ],
          ]),
        ),
      const SectionLabel('Add'),
      Wrap(spacing: Gap.sm, runSpacing: Gap.sm, children: [
        ActionChip(avatar: const Icon(Icons.description_outlined, size: 18), label: const Text('Log file'), onPressed: () => _edit(context, ref, kind: LogKind.file)),
        ActionChip(avatar: const Icon(Icons.dns_outlined, size: 18), label: const Text('System journal'), onPressed: () => _edit(context, ref, kind: LogKind.journal)),
        ActionChip(avatar: const Icon(Icons.inventory_2_outlined, size: 18), label: const Text('Docker container'), onPressed: () => _edit(context, ref, kind: LogKind.docker)),
      ]),
    ]);
  }
}

class _SourceSheet extends StatefulWidget {
  const _SourceSheet({this.existing, this.kind});
  final LogSource? existing;
  final LogKind? kind;
  @override
  State<_SourceSheet> createState() => _SourceSheetState();
}

class _SourceSheetState extends State<_SourceSheet> {
  late LogKind kind = widget.existing?.kind ?? widget.kind ?? LogKind.file;
  // One draft per kind: a path must never be read as a unit or container.
  late final drafts = {
    for (final k in LogKind.values) k: TextEditingController(text: widget.existing?.kind == k ? widget.existing!.target : (k == LogKind.file && widget.existing == null ? '/var/log/' : '')),
  };
  TextEditingController get target => drafts[kind]!;
  late final label = TextEditingController(text: widget.existing?.label ?? '');
  late int lines = widget.existing?.lines ?? 200;
  String? error;

  @override
  void dispose() {
    for (final d in drafts.values) {
      d.dispose();
    }
    label.dispose();
    super.dispose();
  }

  void _done() {
    final why = LogSource.check(kind, target.text.trim());
    if (why != null) {
      setState(() => error = why);
      return;
    }
    Navigator.pop(context, LogSource(id: widget.existing?.id ?? newSshId(), kind: kind, target: target.text.trim(), label: label.text.trim(), lines: lines));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final preview = () {
      try {
        return LogSource(id: 'p', kind: kind, target: target.text.trim(), lines: lines).command();
      } catch (_) {
        return null;
      }
    }();
    return SheetBody(
      footer: FilledButton(onPressed: _done, child: Text(widget.existing == null ? 'Add and open' : 'Save changes')),
      children: [
        Text(widget.existing == null ? 'Add a log' : 'Edit log', style: t.titleLarge),
        const SizedBox(height: Gap.md),
        SegmentedButton<LogKind>(
          segments: const [
            ButtonSegment(value: LogKind.file, label: Text('File')),
            ButtonSegment(value: LogKind.journal, label: Text('Journal')),
            ButtonSegment(value: LogKind.docker, label: Text('Docker')),
          ],
          selected: {kind},
          onSelectionChanged: (s) => setState(() => (kind = s.first, error = null)),
        ),
        const SizedBox(height: Gap.md),
        TextField(
          key: ValueKey(kind),
          controller: target,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontFamily: 'JetBrainsMono'),
          decoration: InputDecoration(
            labelText: switch (kind) { LogKind.file => 'Path', LogKind.journal => 'Unit (optional)', LogKind.docker => 'Container' },
            hintText: switch (kind) { LogKind.file => '/var/log/nginx/error.log', LogKind.journal => 'nginx.service', LogKind.docker => 'web' },
            helperText: switch (kind) { LogKind.file => 'Absolute path or ~/path', LogKind.journal => 'All units if empty', LogKind.docker => 'Container name or ID' },
            errorText: error,
          ),
          onChanged: (_) => setState(() => error = null),
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _done(),
        ),
        const SizedBox(height: Gap.md),
        TextField(controller: label, decoration: const InputDecoration(labelText: 'Name (optional)', counterText: ''), maxLength: 80),
        const SizedBox(height: Gap.md),
        Row(children: [
          Expanded(child: Text('Show recent lines before following', style: t.bodyMedium)),
          const SizedBox(width: Gap.sm),
          DropdownButton<int>(value: lines, items: [for (final n in const [50, 200, 1000]) DropdownMenuItem(value: n, child: Text('$n lines'))], onChanged: (v) => setState(() => lines = v ?? 200)),
        ]),
        if (preview != null) ...[
          const SizedBox(height: Gap.sm),
          Text('Command on host (read-only)', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
          SelectableText(preview, style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12)),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------- history

class _History extends ConsumerWidget {
  const _History({required this.host});
  final SshHost host;

  static (IconData, Color) _look(SshEventKind k) => switch (k) {
        SshEventKind.connected || SshEventKind.reconnected || SshEventKind.recovered => (Icons.check_circle_rounded, const Color(0xff2e9e6b)),
        SshEventKind.stalled => (Icons.hourglass_bottom_rounded, const Color(0xffc98a1a)),
        SshEventKind.reconnecting => (Icons.sync_rounded, const Color(0xffc98a1a)),
        SshEventKind.lost || SshEventKind.gaveUp || SshEventKind.failed => (Icons.link_off_rounded, const Color(0xffd9534f)),
        SshEventKind.disconnected => (Icons.logout_rounded, const Color(0xff8a8a8a)),
        SshEventKind.hostKeyTrusted => (Icons.fingerprint_rounded, const Color(0xff5b8def)),
      };

  static String _title(SshEventKind k) => switch (k) {
        SshEventKind.connected => 'Connected',
        SshEventKind.failed => 'Could not connect',
        SshEventKind.stalled => 'Host stopped answering',
        SshEventKind.recovered => 'Host answering again',
        SshEventKind.lost => 'Connection lost',
        SshEventKind.reconnecting => 'Reconnecting',
        SshEventKind.reconnected => 'Reconnected',
        SshEventKind.gaveUp => 'Gave up reconnecting',
        SshEventKind.disconnected => 'Disconnected',
        SshEventKind.hostKeyTrusted => 'Server key trusted',
      };

  static String _ms(SshEventKind k, int ms) => switch (k) {
        SshEventKind.stalled => 'last reply took $ms ms',
        SshEventKind.recovered => 'silent for ${(ms / 1000).toStringAsFixed(1)} s',
        _ => ms >= 1000 ? '${(ms / 1000).toStringAsFixed(1)} s' : '$ms ms',
      };

  static String _clock(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final events = ref.watch(_historyProvider(host.id));
    return events.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => ListView(padding: const EdgeInsets.all(Gap.lg), children: [SshErrorPanel('History could not be read.', onRetry: () => ref.invalidate(_historyProvider(host.id)))]),
      data: (list) {
        final now = DateTime.now();
        final loc = MaterialLocalizations.of(context);
        final day = now.subtract(const Duration(hours: 24));
        final recent = list.where((e) => e.at.isAfter(day)).toList();
        int count(SshEventKind k) => recent.where((e) => e.kind == k).length;
        final reconnects = recent.where((e) => e.kind == SshEventKind.reconnected && e.ms != null).map((e) => e.ms!).toList();
        return ListView(padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.xxl), children: [
          Text('Terminal connection events for ${host.title}, kept on this phone only (last 200).', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
          const SizedBox(height: Gap.md),
          Panel(
            child: Wrap(spacing: Gap.xl, runSpacing: Gap.sm, children: [
              _Stat('Last 24 h', _plural(count(SshEventKind.connected) + count(SshEventKind.reconnected), 'connect')),
              _Stat('Drops', '${count(SshEventKind.lost)}'),
              _Stat('Stalls', '${count(SshEventKind.stalled)}'),
              if (reconnects.isNotEmpty) _Stat('Reconnect', '~${(reconnects.reduce((a, b) => a + b) / reconnects.length / 1000).toStringAsFixed(1)} s'),
            ]),
          ),
          if (list.isEmpty)
            const EmptyPanel(icon: Icons.history_rounded, title: 'Nothing yet', message: 'Connections to this host from the terminal appear here.')
          else
            Panel(
              padding: EdgeInsets.zero,
              child: Column(children: [
                for (final (i, e) in list.indexed) ...[
                  if (i == 0 || historyDay(list[i - 1].at, now, loc) != historyDay(e.at, now, loc))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.lg, Gap.xs),
                      child: Align(alignment: Alignment.centerLeft, child: Text(historyDay(e.at, now, loc), style: t.labelMedium?.copyWith(color: c.onSurfaceVariant))),
                    )
                  else
                    const Divider(height: 1),
                  ListTile(
                    dense: true,
                    leading: Icon(_look(e.kind).$1, color: _look(e.kind).$2, size: 20),
                    title: Text(_title(e.kind)),
                    subtitle: Text([
                      if (e.tab.isNotEmpty) e.tab,
                      // "shell"/"tmux" only repeats the tab name.
                      if (e.detail.isNotEmpty && !(e.tab.isNotEmpty && (e.detail == 'shell' || e.detail == 'tmux'))) e.detail,
                      if (e.ms != null) _ms(e.kind, e.ms!),
                    ].join(' · ')),
                    trailing: Text(_clock(e.at), style: t.bodySmall?.copyWith(color: c.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
                  ),
                ],
              ]),
            ),
          if (list.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  HapticFeedback.selectionClick();
                  await ref.read(sshEventLogProvider).clear(host.id);
                  ref.read(sshEventsVersionProvider.notifier).state++;
                },
                icon: const Icon(Icons.delete_sweep_outlined),
                label: const Text('Clear history'),
              ),
            ),
        ]);
      },
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value);
  final String label, value;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Text(label, style: t.labelSmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
      Text(value, style: t.titleMedium),
    ]);
  }
}

String _plural(int n, String word) => '$n $word${n == 1 ? '' : 's'}';

/// The connection a log viewer reads through: an open terminal tab, or one
/// of its own. Switching to a fresh one closes the previous own connection.
class ViewerConnection {
  TerminalSessionController? _tab;
  SshTransport? _own;
  ValueNotifier<bool>? _up;

  /// The health of whichever connection is in use (follows a switch).
  final health = ValueNotifier(const LinkHealth());
  ValueListenable<LinkHealth>? _src;
  void _follow(ValueListenable<LinkHealth> h) {
    _src?.removeListener(_copy);
    _src = h..addListener(_copy);
    _copy();
  }

  void _copy() => health.value = _src!.value;

  /// Non-null while following through a tab: true when that tab is connected.
  ValueListenable<bool>? get tabUp => _up;

  void useTab(TerminalSessionController c) {
    _tab = c;
    _up = ValueNotifier(c.phase == TerminalPhase.connected);
    c.addListener(_tabChanged);
    _follow(c.health);
  }

  void _tabChanged() => _up?.value = _tab?.phase == TerminalPhase.connected;

  bool disposed = false;

  /// Takes [t] over (and closes the previous own connection). Returns false,
  /// closing [t], when the viewer has already gone away.
  bool useOwn(SshTransport t) {
    if (disposed) {
      t.close();
      return false;
    }
    _tab?.removeListener(_tabChanged);
    _tab = null;
    _up = null;
    _own?.close();
    _own = t;
    _follow(t.health);
    return true;
  }

  Future<ExecStream> stream(String command) {
    final o = _own;
    if (o != null) return o.stream(command);
    final c = _tab;
    if (c == null) throw StateError('Not connected');
    return c.stream(command);
  }

  void dispose() {
    disposed = true;
    _src?.removeListener(_copy);
    _tab?.removeListener(_tabChanged);
    _own?.close();
    _own = null;
  }
}

/// History groups by calendar day (not "24 h ago"): Today, Yesterday, a date.
String historyDay(DateTime t, DateTime now, MaterialLocalizations loc) {
  // UTC dates: a local day can be 23 or 25 h long around DST changes.
  final diff = DateTime.utc(now.year, now.month, now.day).difference(DateTime.utc(t.year, t.month, t.day)).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  return t.year == now.year ? loc.formatMediumDate(t) : loc.formatFullDate(t);
}
