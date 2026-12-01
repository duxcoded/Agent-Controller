import 'dart:async';
import 'package:flutter/material.dart';
import '../engine/link_health.dart';
import '../engine/terminal_session_controller.dart';

Color qualityColor(LinkQuality q) => switch (q) {
      LinkQuality.good => const Color(0xff2e9e6b),
      LinkQuality.fair => const Color(0xffc9a227),
      LinkQuality.poor => const Color(0xffd9822b),
      LinkQuality.stalled || LinkQuality.lost => const Color(0xffd9534f),
      LinkQuality.unknown => const Color(0xff8a8a8a),
    };

String qualityLabel(LinkHealth h) => switch (h.quality) {
      LinkQuality.unknown => 'measuring…',
      LinkQuality.good => '${h.rttMs} ms',
      LinkQuality.fair => '${h.rttMs} ms · uneven',
      LinkQuality.poor => '${h.rttMs} ms · poor',
      LinkQuality.stalled => 'not responding',
      LinkQuality.lost => 'lost',
    };

/// Under the app bar: what is going on with the connection and what the
/// user can do. Nothing is shown while it is healthy.
class ConnectionBanner extends StatefulWidget {
  const ConnectionBanner({super.key, required this.controller, required this.isTmux, this.onConnectAgain, this.onReconnect, this.onHistory});
  final TerminalSessionController controller;
  final bool isTmux;
  /// Quick-connect tabs keep no sign-in: offer to start over instead.
  final VoidCallback? onConnectAgain;
  /// Saved-host shells that cannot reconnect in place: a new shell in a new
  /// tab (the same action as the menu's).
  final VoidCallback? onReconnect;
  /// Saved hosts: this host's connection history.
  final VoidCallback? onHistory;
  @override
  State<ConnectionBanner> createState() => _ConnectionBannerState();
}

class _ConnectionBannerState extends State<ConnectionBanner> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // Countdown to the next attempt.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.controller.phase == TerminalPhase.reconnecting) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Widget _bar({required Color color, required IconData icon, required String text, List<Widget> actions = const [], bool busy = false}) => Material(
        color: color.withValues(alpha: 0.18),
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 8, 8, actions.isEmpty ? 8 : 2),
          // Text gets the full width; actions sit under it, right-aligned, so
          // two buttons never squeeze the message into a narrow column.
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: busy ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: color)) : Icon(icon, size: 18, color: color),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 12.5, height: 1.3))),
            ]),
            if (actions.isNotEmpty) Align(alignment: Alignment.centerRight, child: Wrap(spacing: 4, children: actions)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    // Full-size touch targets (48 dp): these are the buttons people need
    // most when the connection is shaky.
    final btn = TextButton.styleFrom(foregroundColor: Colors.white, minimumSize: const Size(48, 48));
    switch (c.phase) {
      case TerminalPhase.connected:
        return ValueListenableBuilder<LinkHealth>(
          valueListenable: c.health,
          builder: (context, h, _) {
            if (h.quality != LinkQuality.stalled) return const SizedBox.shrink();
            final s = ((h.waitingMs ?? 0) / 1000).round();
            // The phone's network is as likely as the host: don't blame it.
            return _bar(
              color: qualityColor(LinkQuality.stalled),
              icon: Icons.wifi_off_rounded,
              busy: true,
              text: 'No reply for $s s. The connection may recover; what you type now may not arrive.${widget.isTmux ? ' Programs in tmux keep running if the host is up.' : ''}',
              actions: [if (widget.onHistory != null) TextButton(style: btn, onPressed: widget.onHistory, child: const Text('History'))],
            );
          },
        );
      case TerminalPhase.reconnecting:
        final at = c.nextRetryAt;
        final secs = at == null ? null : at.difference(DateTime.now()).inSeconds.clamp(0, 999);
        return _bar(
          color: qualityColor(LinkQuality.poor),
          icon: Icons.sync_rounded,
          busy: at == null,
          text: at == null ? 'Reconnecting to the tmux session…' : 'Connection lost. Reattaching in $secs s (try ${c.attempt + 1}).',
          actions: [
            if (at != null) TextButton(style: btn, onPressed: c.reconnectNow, child: const Text('Retry now')),
            TextButton(style: btn, onPressed: c.stopReconnecting, child: const Text('Stop retrying')),
          ],
        );
      case TerminalPhase.closed:
        final reason = c.lostReason;
        if (reason == null) return const SizedBox.shrink();
        if (c.endedOnHost) {
          // Not a failure: the shell or tmux ended by itself.
          return _bar(
            color: const Color(0xff8a8a8a),
            icon: Icons.info_outline_rounded,
            text: reason,
            actions: [
              if (c.canReconnect && !c.tmuxGone) TextButton(style: btn, onPressed: c.reconnectNow, child: Text(widget.isTmux ? 'Attach again' : 'New shell')),
              if (!c.canReconnect && widget.onReconnect != null) TextButton(style: btn, onPressed: widget.onReconnect, child: const Text('New shell')),
            ],
          );
        }
        return _bar(
          color: qualityColor(LinkQuality.lost),
          icon: Icons.link_off_rounded,
          text: widget.isTmux
              ? '$reason Typed input will not be resent.'
              : '$reason The previous shell may have stopped; typed input will not be resent.',
          actions: [
            if (c.canReconnect) TextButton(style: btn, onPressed: c.reconnectNow, child: Text(widget.isTmux ? 'Reconnect' : 'Reconnect · new shell')),
            if (!c.canReconnect && widget.onReconnect != null) TextButton(style: btn, onPressed: widget.onReconnect, child: const Text('Reconnect · new shell')),
            if (!c.canReconnect && widget.onReconnect == null && widget.onConnectAgain != null) TextButton(style: btn, onPressed: widget.onConnectAgain, child: const Text('Connect again')),
            if (widget.onHistory != null) TextButton(style: btn, onPressed: widget.onHistory, child: const Text('History')),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }
}
