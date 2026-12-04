import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import 'desk_session.dart';

/// On a PC's page: "View screen" (mockup 1). Only in builds with remote desktop,
/// for a PC this phone verified (signed, readable box) that is online and has
/// Remote Desktop switched on. While it shows, the connection is prepared
/// (TURN, sockets, offer, relay connection) so the tap only signs and sends.
class PcDeskSection extends ConsumerStatefulWidget {
  const PcDeskSection({super.key, required this.device});
  final Device device;
  @override
  ConsumerState<PcDeskSection> createState() => _PcDeskSectionState();
}

class _PcDeskSectionState extends ConsumerState<PcDeskSection> {
  bool get _shown => deskEnabled && widget.device.remoteDesktop && widget.device.online;

  void _warm() {
    final config = ref.read(configProvider);
    if (_shown && config != null) {
      DeskWarmup.instance.start(config, widget.device.id);
    } else {
      DeskWarmup.instance.stop(widget.device.id);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _warm(); });
  }

  @override
  void didUpdateWidget(PcDeskSection old) {
    super.didUpdateWidget(old);
    if (old.device.remoteDesktop != widget.device.remoteDesktop || old.device.online != widget.device.online) _warm();
  }

  @override
  void dispose() {
    DeskWarmup.instance.stop(widget.device.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SectionLabel('Remote Desktop'),
      Panel(
        padding: EdgeInsets.zero,
        child: ListTile(
          leading: const Icon(Icons.desktop_windows_rounded, size: 20),
          title: const Text('View this PC\'s screen'),
          subtitle: const Text('End-to-end encrypted'),
          trailing: FilledButton(
            onPressed: () async {
              await context.push('/desk/${widget.device.id}');
              // Back from the screen: prepare the next one.
              if (mounted) _warm();
            },
            child: const Text('View screen'),
          ),
        ),
      ),
    ]);
  }
}
