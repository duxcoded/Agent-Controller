import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../shared/components.dart';
import '../domain/host_link.dart';
import '../terminal/connect.dart';
import 'link_status_provider.dart';

/// On a PC's page: saved SSH hosts linked to this PC, with a way into a
/// terminal. A shortcut only; hosts are managed on the SSH screen. Uses the
/// recomputed link status, so a link that no longer holds is never shown
/// as verified.
class PcSshSection extends ConsumerWidget {
  const PcSshSection({super.key, required this.deviceId});
  final String deviceId;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hosts = (ref.watch(sshHostsProvider).valueOrNull ?? const []).where((h) => h.link?.deviceId == deviceId).toList();
    final shown = [for (final h in hosts) (h, watchLinkStatus(ref, h))].where((e) => e.$2 != LinkStatus.unavailable && e.$2 != LinkStatus.none).toList();
    if (shown.isEmpty) return const SizedBox.shrink();
    final c = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SectionLabel('SSH'),
      Panel(
        padding: EdgeInsets.zero,
        child: Column(children: [
          for (final (h, status) in shown)
            ListTile(
              leading: Icon(
                switch (status) { LinkStatus.verified => Icons.verified_rounded, LinkStatus.stale => Icons.warning_amber_rounded, _ => Icons.link_rounded },
                size: 20,
                color: switch (status) { LinkStatus.verified => c.primary, LinkStatus.stale => c.tertiary, _ => c.onSurfaceVariant },
              ),
              title: Text(h.title),
              subtitle: Text('${h.subtitle} · ${switch (status) { LinkStatus.verified => 'verified', LinkStatus.stale => 'verify again', _ => 'not verified' }}'),
              onTap: () => context.push('/ssh/host/${h.id}'),
              trailing: FilledButton.tonal(onPressed: () => connectHost(context, h), child: const Text('Terminal')),
            ),
        ]),
      ),
    ]);
  }
}
