import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../shared/components.dart';
import '../data/host_store.dart';
import '../data/recent_tmux.dart';
import '../domain/host.dart';
import '../engine/ssh_sessions.dart';
import '../terminal/connect.dart';
import '../terminal/terminal_page.dart';
import '../terminal/tab_status.dart';
import 'error_panel.dart';

/// The SSH screen: open terminals, saved hosts, and the tools around them
/// (keychain, known hosts; SFTP later). Works without pairing or an account.
class SshHomePage extends ConsumerWidget {
  const SshHomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final terminals = ref.watch(sshSessionsProvider).all;
    final hosts = ref.watch(sshHostsProvider);
    ref.watch(sshVaultSweepProvider);
    return PageFrame(
      title: 'SSH',
      subtitle: 'Connect directly from this phone. SSH does not use the Pygg Sync relay; hosts and keys stay on this phone.',
      actions: [IconButton(tooltip: 'Add host', onPressed: () => context.push('/ssh/host/new'), icon: const Icon(Icons.add_rounded))],
      children: [
        if (terminals.isNotEmpty) ...[
          const SectionLabel('Open terminals'),
          Panel(
            padding: EdgeInsets.zero,
            child: Column(children: [
              for (final (i, term) in terminals.indexed) ...[
                if (i > 0) const Divider(height: 1),
                ListTile(
                  leading: Icon(Icons.terminal_rounded, color: tabStatus(term.controller).color),
                  title: Text(term.title),
                  subtitle: Text('${tabStatus(term.controller).label} · ${term.endpoint.canonical}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(builder: (_) => TerminalPage(terminalId: term.id))),
                ),
              ],
            ]),
          ),
        ],
        ResumeTmuxList(terminals: terminals, hosts: hosts.valueOrNull ?? const []),
        const SizedBox(height: Gap.xs),
        Row(children: [
          Expanded(child: FilledButton.tonalIcon(onPressed: () => context.push('/ssh/host/new'), icon: const Icon(Icons.add_rounded), label: const Text('Add host'))),
          const SizedBox(width: Gap.sm),
          Expanded(child: OutlinedButton.icon(onPressed: () => context.push('/ssh/quick'), icon: const Icon(Icons.bolt_rounded), label: const Text('Quick connect'))),
        ]),
        Padding(
          padding: const EdgeInsets.only(top: Gap.xs),
          child: Text('Quick connect is for a one-off: sign-in details are not saved.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
        ),
        const SectionLabel('Hosts'),
        switch (hosts) {
          AsyncData(:final value) when value.isEmpty => EmptyPanel(
              icon: Icons.dns_outlined,
              title: 'No saved hosts',
              message: 'Save a server once, then connect with one tap. Or use Quick connect for a one-off.',
              action: FilledButton.icon(onPressed: () => context.push('/ssh/host/new'), icon: const Icon(Icons.add_rounded), label: const Text('Add host')),
            ),
          AsyncData(:final value) => Panel(
              padding: EdgeInsets.zero,
              child: Column(children: [
                for (final (i, h) in _sorted(value).indexed) ...[
                  if (i > 0) const Divider(height: 1),
                  _HostRow(host: h),
                ],
              ]),
            ),
          AsyncError(:final error) => SshErrorPanel(
              error is SshStoreDamaged ? '$error Nothing was changed.' : 'Saved hosts could not be read from this phone\'s secure storage.',
              onRetry: () => ref.invalidate(sshHostsProvider),
            ),
          _ => const SizedBox(height: 48),
        },
        const SectionLabel('Tools'),
        Panel(
          padding: EdgeInsets.zero,
          child: Column(children: [
            ListTile(leading: const Icon(Icons.key_rounded), title: const Text('Keychain'), subtitle: const Text('Your private keys, used to sign in'), trailing: const Icon(Icons.chevron_right_rounded), onTap: () => context.push('/ssh/keys')),
            const Divider(height: 1),
            ListTile(leading: const Icon(Icons.fingerprint_rounded), title: const Text('Known hosts'), subtitle: const Text('Server keys this phone trusts, to recognise hosts'), trailing: const Icon(Icons.chevron_right_rounded), onTap: () => context.push('/ssh/known-hosts')),
          ]),
        ),
      ],
    );
  }

  static List<SshHost> _sorted(List<SshHost> hosts) => [...hosts]..sort((a, b) {
      final la = a.lastConnectedAt, lb = b.lastConnectedAt;
      if (la != null || lb != null) {
        if (la == null) return 1;
        if (lb == null) return -1;
        return lb.compareTo(la);
      }
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
}

class _HostRow extends ConsumerWidget {
  const _HostRow({required this.host});
  final SshHost host;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = Theme.of(context).colorScheme;
    final tabs = ref.watch(sshSessionsProvider).all.where((x) => x.hostId == host.id).toList();
    // Each tab keeps its own state; a host never gets one merged "connected".
    final status = switch (tabs.length) {
      0 => null,
      1 => tabStatus(tabs.single.controller),
      _ => (label: '${tabs.length} terminals', color: c.primary),
    };
    return ListTile(
      leading: CircleAvatar(backgroundColor: c.secondaryContainer, child: Icon(Icons.dns_rounded, color: c.onSecondaryContainer, size: 20)),
      title: Text(host.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: status == null
          ? Text(host.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis)
          : Row(children: [
              Container(width: 8, height: 8, decoration: BoxDecoration(color: status.color, shape: BoxShape.circle)),
              const SizedBox(width: 6),
              Flexible(child: Text('${status.label} · ${host.subtitle}', maxLines: 1, overflow: TextOverflow.ellipsis)),
            ]),
      // Tapping the row opens the host page. The button goes to this host's
      // terminal: the open one if there is one (no accidental duplicates),
      // else a new connection.
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        FilledButton.tonal(
          onPressed: () => tabs.isEmpty
              ? connectHost(context, host)
              : Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(builder: (_) => TerminalPage(terminalId: tabs.last.id))),
          child: const Text('Terminal'),
        ),
        Icon(Icons.chevron_right_rounded, color: c.onSurfaceVariant),
      ]),
      onTap: () => context.push('/ssh/host/${host.id}'),
    );
  }
}

/// SSH on Home: open terminals and recent hosts, or a way in when there are
/// none. Shown paired or not.
class SshHomeSection extends ConsumerWidget {
  const SshHomeSection({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final terminals = ref.watch(sshSessionsProvider).all;
    final hosts = ref.watch(sshHostsProvider).valueOrNull ?? const <SshHost>[];
    final recent = SshHomePage._sorted(hosts).take(3).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionLabel('SSH', action: 'Open SSH', onAction: () => context.push('/ssh')),
      if (terminals.isEmpty && recent.isEmpty)
        Panel(
          padding: EdgeInsets.zero,
          child: ListTile(
            leading: Icon(Icons.terminal_rounded, color: c.primary),
            title: const Text('SSH terminal'),
            subtitle: Text('Connect straight to your servers. No pairing or account needed.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => context.push('/ssh'),
          ),
        )
      else
        Panel(
          padding: EdgeInsets.zero,
          child: Column(children: [
            for (final term in terminals)
              ListTile(
                leading: Icon(Icons.terminal_rounded, color: tabStatus(term.controller).color),
                title: Text(term.title),
                subtitle: Text(tabStatus(term.controller).label),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(builder: (_) => TerminalPage(terminalId: term.id))),
              ),
            for (final r in resumable(ref, terminals, hosts).take(2)) _ResumeTile(r: r, host: hosts.firstWhere((h) => h.id == r.hostId)),
            for (final h in recent.where((h) => !terminals.any((x) => x.hostId == h.id)))
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: Text(h.title),
                subtitle: Text(h.subtitle),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => context.push('/ssh/host/${h.id}'),
              ),
          ]),
        ),
    ]);
  }
}

/// Recent tmux sessions with no open tab (e.g. after Android ended the app):
/// one tap to attach again. Newest first.
List<RecentTmux> resumable(WidgetRef ref, List<LiveTerminal> terminals, List<SshHost> hosts) => [
      for (final r in ref.watch(sshRecentTmuxProvider).valueOrNull ?? const <RecentTmux>[])
        if (hosts.any((h) => h.id == r.hostId) && !terminals.any((t) => t.hostId == r.hostId && t.tmuxSession == r.name)) r,
    ];

class ResumeTmuxList extends ConsumerWidget {
  const ResumeTmuxList({super.key, required this.terminals, required this.hosts});
  final List<LiveTerminal> terminals;
  final List<SshHost> hosts;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = resumable(ref, terminals, hosts).take(3).toList();
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SectionLabel('Resume tmux'),
      Panel(
        padding: EdgeInsets.zero,
        child: Column(children: [
          for (final (i, r) in list.indexed) ...[
            if (i > 0) const Divider(height: 1),
            _ResumeTile(r: r, host: hosts.firstWhere((h) => h.id == r.hostId), withMenu: true),
          ],
        ]),
      ),
    ]);
  }
}

class _ResumeTile extends ConsumerWidget {
  const _ResumeTile({required this.r, required this.host, this.withMenu = false});
  final RecentTmux r;
  final SshHost host;
  final bool withMenu;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = Theme.of(context).colorScheme;
    Future<void> forget() async {
      final store = ref.read(sshRecentTmuxStoreProvider), version = ref.read(sshDataVersionProvider.notifier);
      await store.forget(r.hostId, r.name);
      version.state++;
    }

    return ListTile(
      leading: Icon(Icons.view_quilt_rounded, color: c.primary),
      title: Text(r.name, style: const TextStyle(fontFamily: 'JetBrainsMono'), maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text('tmux on ${host.title}', maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        // If the session has ended, the tab says so and nothing retries.
        FilledButton.tonal(onPressed: () => connectHost(context, host, tmuxSession: r.name, tmuxCreated: r.created), child: const Text('Resume')),
        if (withMenu)
          PopupMenuButton<String>(
            tooltip: 'More for ${r.name}',
            onSelected: (_) => forget(),
            itemBuilder: (_) => const [PopupMenuItem(value: 'forget', child: Text('Forget'))],
          ),
      ]),
    );
  }
}
