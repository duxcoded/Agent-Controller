import 'package:flutter/material.dart';
import '../engine/link_health.dart';
import '../engine/terminal_session_controller.dart';

/// One answer to "how is this terminal?", used everywhere a tab is listed
/// (Home, SSH screen, host page, switcher) and in the terminal title, so no
/// place says Connected while another says the host is not responding.
({String label, Color color}) tabStatus(TerminalSessionController c) {
  const green = Color(0xff2e9e6b), amber = Color(0xffc98a1a), red = Color(0xffd9534f), grey = Color(0xff8a8a8a);
  switch (c.phase) {
    case TerminalPhase.idle:
    case TerminalPhase.connecting:
      return (label: 'Connecting…', color: amber);
    case TerminalPhase.reconnecting:
      return (label: 'Reconnecting…', color: amber);
    case TerminalPhase.failed:
      return (label: 'Not connected', color: red);
    case TerminalPhase.closed:
      if (c.tmuxGone) return (label: 'Session ended', color: grey);
      if (c.endedOnHost) return (label: c.autoReconnect ? 'Detached' : 'Shell ended', color: grey);
      return (label: c.lostReason == null ? 'Disconnected' : 'Connection lost', color: grey);
    case TerminalPhase.connected:
      final h = c.health.value;
      if (c.checking && h.quality != LinkQuality.stalled) return (label: 'Checking connection…', color: amber);
      return switch (h.quality) {
        LinkQuality.stalled || LinkQuality.lost => (label: 'No reply', color: red),
        LinkQuality.poor => (label: 'Connected · slow (${h.rttMs} ms)', color: const Color(0xffd9822b)),
        LinkQuality.fair => (label: 'Connected · ${h.rttMs} ms, uneven', color: const Color(0xffc9a227)),
        LinkQuality.good => (label: 'Connected · ${h.rttMs} ms', color: green),
        LinkQuality.unknown => (label: 'Connected', color: green),
      };
  }
}
