import 'package:flutter/material.dart';

/// Visual-only illustration. Never use it as the source of a session status.
enum MascotPose { welcome, mobile, coding, syncing, running, waiting, success, offline, error }

class SyncMascot extends StatelessWidget {
  const SyncMascot(this.pose, {super.key, this.size = 96, this.animated = true});
  final MascotPose pose;
  final double size;
  final bool animated;
  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.of(context).disableAnimations ||
        MediaQuery.of(context).accessibleNavigation || !TickerMode.valuesOf(context).enabled;
    final path = 'assets/mascots/${pose.name}.${animated && !reduce ? 'gif' : 'png'}';
    return ExcludeSemantics(child: SizedBox.square(
      dimension: size,
      child: Image.asset(path, key: ValueKey(path), fit: BoxFit.contain,
        cacheWidth: 256, cacheHeight: 256, excludeFromSemantics: true,
        errorBuilder: (_, __, ___) => const SizedBox.shrink()),
    ));
  }
}
