import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../domain/endpoint.dart';
import 'terminal_session_controller.dart';

/// One open terminal: lives here, not in a page, so leaving the terminal
/// screen keeps the connection. Closed only by an explicit Close.
class LiveTerminal {
  LiveTerminal({required this.id, required this.title, required this.endpoint, required this.controller, this.hostId, this.tmuxSession});
  final String id;
  final String title;
  final HostEndpoint endpoint;
  final TerminalSessionController controller;
  final String? hostId;
  /// Set when this tab is attached to a tmux session: closing it detaches.
  final String? tmuxSession;
}

/// Open terminals on this phone. Limited so a burst of taps cannot open
/// dozens of sockets; the RFC's starting point is 8.
class SshSessions extends ChangeNotifier with WidgetsBindingObserver {
  SshSessions({this.limit = 8, bool watchLifecycle = true, Stream<Object?>? networkEvents}) {
    if (watchLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _watching = true;
    }
    // A network came up (Wi-Fi back, switched to mobile data…): check every
    // tab now, and retry a waiting reconnect at once instead of after its
    // backoff. A network change alone never marks a tab as lost.
    _net = networkEvents?.listen((e) {
      if (e == 'available') networkAvailable();
    }, onError: (Object _) {});
  }
  bool _watching = false;
  StreamSubscription<Object?>? _net;

  void networkAvailable() {
    for (final t in _list) {
      t.controller.checkNow();
      t.controller.retrySoon();
    }
  }

  /// Back in the foreground: Android may have frozen the sockets while the
  /// app was in the background. Ping every tab now, and retry waiting
  /// reconnects at once instead of after their backoff.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    for (final t in _list) {
      t.controller.checkNow();
      t.controller.retrySoon();
    }
  }
  final int limit;
  final _list = <LiveTerminal>[];
  int _seq = 0;

  List<LiveTerminal> get all => List.unmodifiable(_list);
  bool get full => _list.length >= limit;
  LiveTerminal? byId(String id) => _list.where((t) => t.id == id).firstOrNull;

  LiveTerminal add({required String title, required HostEndpoint endpoint, required TerminalSessionController controller, String? hostId, String? tmuxSession}) {
    if (full) throw StateError('Too many open terminals');
    final t = LiveTerminal(id: 't${++_seq}', title: title, endpoint: endpoint, controller: controller, hostId: hostId, tmuxSession: tmuxSession);
    _list.add(t);
    controller.addListener(notifyListeners);
    controller.health.addListener(notifyListeners);
    notifyListeners();
    return t;
  }

  /// Closes the connection and forgets the tab.
  void close(String id) {
    final t = byId(id);
    if (t == null) return;
    _list.remove(t);
    t.controller.removeListener(notifyListeners);
    t.controller.health.removeListener(notifyListeners);
    t.controller.dispose();
    notifyListeners();
  }

  void closeAll() {
    for (final t in List.of(_list)) {
      close(t.id);
    }
  }

  @override
  void dispose() {
    if (_watching) WidgetsBinding.instance.removeObserver(this);
    _net?.cancel();
    closeAll();
    super.dispose();
  }
}

/// "available" when Android reports a usable network (see MainActivity).
const _networkChannel = EventChannel('vn.inviv.pyggsync/network');

final sshSessionsProvider = ChangeNotifierProvider<SshSessions>((ref) => SshSessions(networkEvents: _networkChannel.receiveBroadcastStream()));
