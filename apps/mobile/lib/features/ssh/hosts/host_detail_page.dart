import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/models.dart';
import '../../../core/state.dart';
import '../../../shared/components.dart';
import '../../devices/devices.dart';
import '../../sessions/new_session.dart';
import '../domain/host.dart';
import '../domain/host_link.dart';
import '../engine/ssh_sessions.dart';
import '../terminal/connect.dart';
import '../terminal/terminal_page.dart';
import '../engine/terminal_session_controller.dart';
import '../sftp/sftp_page.dart';
import '../terminal/tmux_sheet.dart';
import 'host_link_flow.dart';
import 'link_status_provider.dart';
import '../terminal/tab_status.dart';

/// One saved host: connect, its open terminals, and — when linked to a
/// paired PC — that PC's AI status next to the SSH side.
class HostDetailPage extends ConsumerWidget {
  const HostDetailPage({super.key, required this.hostId});
  final String hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hosts = ref.watch(sshHostsProvider);
    final host = hosts.valueOrNull?.where((h) => h.id == hostId).firstOrNull;
    if (host == null) {
      return PageFrame(title: 'Host', subtitle: '', children: [
        if (hosts.isLoading) const Center(child: CircularProgressIndicator()) else const EmptyPanel(icon: Icons.dns_outlined, title: 'Host not found', message: 'It may have been deleted.'),
      ]);
    }
    final terminals = ref.watch(sshSessionsProvider).all.where((x) => x.hostId == host.id).toList();
    return PageFrame(
      title: host.title,
      subtitle: '${host.subtitle} · ${host.auth == HostAuth.key ? 'key' : (host.passwordSaved ? 'saved password' : 'password required at connect')}',
      actions: [IconButton(tooltip: 'Edit host', onPressed: () => context.push('/ssh/host/${host.id}/edit'), icon: const Icon(Icons.edit_outlined))],
      children: [
        // With terminals already open (listed below), this one makes another.
        FilledButton.icon(onPressed: () => connectHost(context, host), icon: Icon(terminals.isEmpty ? Icons.terminal_rounded : Icons.add_rounded), label: Text(terminals.isEmpty ? 'Open terminal' : 'New terminal')),
        const SizedBox(height: Gap.sm),
        Row(children: [
          Expanded(child: OutlinedButton.icon(onPressed: () => _files(context, ref, host), icon: const Icon(Icons.folder_open_rounded), label: const Text('Files'))),
          const SizedBox(width: Gap.sm),
          Expanded(child: OutlinedButton.icon(onPressed: () => _tmux(context, ref, host), icon: const Icon(Icons.view_quilt_rounded), label: const Text('tmux'))),
          const SizedBox(width: Gap.sm),
          Expanded(child: OutlinedButton.icon(onPressed: () => context.push('/ssh/host/${host.id}/logs'), icon: const Icon(Icons.receipt_long_rounded), label: const Text('Logs'))),
        ]),
        if (terminals.isNotEmpty) ...[
          const SectionLabel('Open terminals'),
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
            ]),
          ),
        ],
        const SectionLabel('Linked PC'),
        _LinkSection(host: host),
      ],
    );
  }
}

/// An open, connected terminal tab for [host], if any (its connection is
/// reused for Files and tmux).
LiveTerminal? _liveTab(WidgetRef ref, SshHost host) =>
    ref.read(sshSessionsProvider).all.where((x) => x.hostId == host.id && x.controller.phase == TerminalPhase.connected).firstOrNull;

Future<void> _files(BuildContext context, WidgetRef ref, SshHost host) async {
  final nav = Navigator.of(context, rootNavigator: true);
  final tab = _liveTab(ref, host);
  if (tab != null) {
    await nav.push(MaterialPageRoute<void>(builder: (_) => SftpPage(title: '${host.title} · ${host.endpoint.canonical}', openFs: tab.controller.sftp, ledger: ref.read(sshPartialLedgerProvider), owner: 'host:${host.id}')));
    return;
  }
  final transport = await openToolConnection(context, host);
  if (transport == null || !nav.mounted) return;
  await nav.push(MaterialPageRoute<void>(builder: (_) => SftpPage(title: '${host.title} · ${host.endpoint.canonical}', openFs: transport.sftp, onDispose: transport.close, ledger: ref.read(sshPartialLedgerProvider), owner: 'host:${host.id}')));
}

Future<void> _tmux(BuildContext context, WidgetRef ref, SshHost host) async {
  final tab = _liveTab(ref, host);
  if (tab != null) {
    await showTmuxSheetOn(context, exec: tab.controller.exec, endpoint: host.endpoint, hostId: host.id);
    return;
  }
  final transport = await openToolConnection(context, host);
  if (transport == null || !context.mounted) {
    transport?.close();
    return;
  }
  try {
    await showTmuxSheetOn(context, exec: transport.exec, endpoint: host.endpoint, hostId: host.id);
  } finally {
    transport.close();
  }
}

class _LinkSection extends ConsumerWidget {
  const _LinkSection({required this.host});
  final SshHost host;

  Future<void> _save(WidgetRef ref, SshHost h) async {
    await ref.read(hostStoreProvider).save(h);
    ref.read(sshDataVersionProvider.notifier).state++;
  }

  Future<void> _link(BuildContext context, WidgetRef ref) async {
    final config = ref.read(configProvider);
    if (config == null) return;
    final d = await pickPairedPc(context, ref, current: host.link?.deviceId);
    if (d == null || !context.mounted) return;
    await _save(ref, host.copyWith(link: HostLink(deviceId: d.id, relay: relayOrigin(config.url), verified: false, linkedAt: DateTime.now())));
    if (!context.mounted) return;
    final verify = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Linked to ${d.name}'),
        content: const Text('Verify now? The app connects over SSH and asks Pygg Sync on the host to prove it is this PC.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Later')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Verify')),
        ],
      ),
    );
    if (verify == true && context.mounted) await _verify(context, ref, d.id);
  }

  Future<void> _verify(BuildContext context, WidgetRef ref, String deviceId) async {
    final link = await verifyLink(context, host, deviceId);
    if (link == null) return;
    // Re-read: the host may have been edited meanwhile.
    final fresh = (await ref.read(hostStoreProvider).all()).where((h) => h.id == host.id).firstOrNull;
    if (fresh != null) await _save(ref, fresh.copyWith(link: link));
  }

  Future<void> _unlink(BuildContext context, WidgetRef ref) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Unlink this host?'),
        content: const Text('The PC\'s AI status stops showing here. Nothing changes on the host or the PC.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Unlink')),
        ],
      ),
    );
    if (ok == true) await _save(ref, host.copyWith(unlink: true));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final config = ref.watch(configProvider);
    final devices = config == null ? const <Device>[] : (ref.watch(devicesProvider).valueOrNull ?? const <Device>[]);
    final link = host.link;
    final status = watchLinkStatus(ref, host);
    final device = link == null ? null : devices.where((d) => d.id == link.deviceId).firstOrNull;

    if (status == LinkStatus.none) {
      return Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(config == null ? 'Pair this phone with your relay to see a PC\'s AI sessions next to this host.' : 'If this host is one of your paired PCs, link it to see its AI sessions and approvals here.', style: t.bodyMedium),
          if (config != null) ...[
            const SizedBox(height: Gap.sm),
            OutlinedButton.icon(onPressed: () => _link(context, ref), icon: const Icon(Icons.link_rounded), label: const Text('Link to a paired PC')),
          ],
        ]),
      );
    }

    final (icon, color, label) = switch (status) {
      LinkStatus.verified => (Icons.verified_rounded, c.primary, 'Verified · this SSH host proved it is the paired PC'),
      LinkStatus.manual => (Icons.link_rounded, c.onSurfaceVariant, 'Linked by you · Not verified. The app has not confirmed it is the same machine.'),
      LinkStatus.stale => (Icons.warning_amber_rounded, c.tertiary, 'Verification needs renewal: a PC or server key changed.'),
      _ => (Icons.link_off_rounded, c.error, 'The linked PC is not on this phone\'s relay any more.'),
    };

    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(width: Gap.sm),
          Expanded(child: Text(label, style: t.bodySmall?.copyWith(color: color))),
        ]),
        if (device != null && status != LinkStatus.unavailable) ...[
          const SizedBox(height: Gap.md),
          _AiStatus(device: device),
          const SizedBox(height: Gap.md),
          Wrap(spacing: Gap.sm, runSpacing: Gap.sm, children: [
            FilledButton.tonalIcon(
              onPressed: () => Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(builder: (_) => DeviceDetailPage(deviceId: device.id))),
              icon: const Icon(Icons.computer_rounded),
              label: const Text('Open PC'),
            ),
            OutlinedButton.icon(onPressed: () => showNewSession(context, ref), icon: const Icon(Icons.add_rounded), label: const Text('New AI session')),
          ]),
        ],
        const SizedBox(height: Gap.sm),
        Wrap(spacing: Gap.xs, children: [
          if (status == LinkStatus.manual || status == LinkStatus.stale) TextButton(onPressed: () => _verify(context, ref, link!.deviceId), child: Text(status == LinkStatus.stale ? 'Verify again' : 'Verify')),
          if (status != LinkStatus.unavailable) TextButton(onPressed: () => _link(context, ref), child: const Text('Change PC')),
          TextButton(onPressed: () => _unlink(context, ref), child: const Text('Unlink')),
        ]),
      ]),
    );
  }
}

/// What the linked PC reports through the relay (same data as its PC page).
class _AiStatus extends StatelessWidget {
  const _AiStatus({required this.device});
  final Device device;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final d = device;
    if (d.withheld) return Text('${d.name}: details are end-to-end encrypted for phones this PC trusts.', style: t.bodyMedium);
    final running = d.sessions.where((s) => s.observed && s.status == 'running').length;
    final waiting = d.sessions.where((s) => s.waiting).length;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        StatusDot(color: d.online ? c.primary : c.outline),
        const SizedBox(width: Gap.sm),
        Text(d.name, style: t.titleSmall),
        const SizedBox(width: Gap.sm),
        Text(d.online ? 'online' : 'offline (AI only — SSH may still work)', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
      ]),
      const SizedBox(height: Gap.xs),
      Text(
        [
          if (running > 0) '$running running',
          if (waiting > 0) '$waiting waiting on you',
          if (d.approvals.isNotEmpty) '${d.approvals.length} approval${d.approvals.length == 1 ? '' : 's'}',
          if (d.projects.isNotEmpty) '${d.projects.length} project${d.projects.length == 1 ? '' : 's'}',
          if (running == 0 && waiting == 0 && d.approvals.isEmpty) 'No AI session running',
        ].join(' · '),
        style: t.bodyMedium?.copyWith(color: waiting > 0 || d.approvals.isNotEmpty ? c.tertiary : null),
      ),
    ]);
  }
}
