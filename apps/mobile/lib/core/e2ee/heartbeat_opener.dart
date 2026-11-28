import '../relay_clock.dart';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'envelope.dart';
import 'key_store.dart';
import 'pinned_pcs.dart';

/// What the phone could do with a PC's heartbeat (Device.privacy).
abstract final class Privacy {
  /// No signatures required: plaintext, as before step 4.
  static const plain = 'plain';
  /// Verified with the pinned PC key and opened.
  static const verified = 'verified';
  /// Signed PC, but its heartbeat could not be verified or opened.
  static const unverified = 'unverified';
  /// Signed PC this phone has not paired with face to face.
  static const notPaired = 'not_paired';
  /// The PC no longer seals for this phone.
  static const notTrusted = 'not_trusted';
}

const _hw = IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device);

/// Opens the heartbeats of PCs that require signed commands (docs/51 step 4)
/// and builds the device entry the app shows from the box. From the relay
/// it keeps only liveness, its command states and which approvals are still
/// open; everything else comes from what the PC signed.
class HeartbeatOpener {
  HeartbeatOpener({this.pins = const PinnedPcStore(), this.keys = const E2eeKeyStore(), this.storage = const FlutterSecureStorage(), DateTime Function()? now})
      : _now = now ?? RelayClock.now;
  final PinnedPcStore pins;
  final E2eeKeyStore keys;
  final FlutterSecureStorage storage;
  final DateTime Function() _now;
  static const highWaterKey = 'pygg_e2ee_hw_v1';
  Map<String, (int, int)>? _marks;
  /// Last opened box per PC: the relay serves the same heartbeat on every poll.
  final _cache = <String, (int, int, Map<String, dynamic>)>{};
  /// PCs that put `sentAt` in their boxes (newer agents).
  final _datedBoxes = <String>{};
  static const boxMaxAgeMs = 90000, clockSkewMs = 120000;

  /// Whether a verified box still counts as the PC reporting now: a dated box
  /// no older than 90 s (plus 2 min clock skew); an undated box only from a
  /// PC that never dated its boxes (older agents).
  static bool freshBox(Object? sentAt, int nowMs, {required bool datedBefore}) =>
      sentAt is int ? nowMs - sentAt <= boxMaxAgeMs + clockSkewMs : !datedBefore;

  Future<Map<String, (int, int)>> _loadMarks() async {
    if (_marks != null) return _marks!;
    final m = <String, (int, int)>{};
    try {
      final raw = await storage.read(key: highWaterKey, iOptions: _hw);
      final v = raw == null ? null : jsonDecode(raw);
      if (v is Map) {
        for (final e in v.entries) {
          if (e.value case [final int a, final int b]) m[e.key as String] = (a, b);
        }
      }
    } catch (_) {}
    return _marks = m;
  }

  Future<void> _saveMark(String id, (int, int) mark) async {
    final m = await _loadMarks();
    if (m[id] == mark) return;
    m[id] = mark;
    try {
      await storage.write(key: highWaterKey, value: jsonEncode({for (final e in m.entries) e.key: [e.value.$1, e.value.$2]}), iOptions: _hw);
    } catch (_) {}
  }

  /// The device JSON to parse for one relay entry.
  Future<Map<String, dynamic>> open(Map<String, dynamic> relay) async {
    final id = relay['deviceId'];
    // The pin decides, not the relay's `signed` flag: a relay that drops the
    // flag and the envelope for a PC this phone paired with must not get its
    // own plaintext shown. Only PCs never paired face to face may be plain.
    final pin = id is String ? (await pins.all())[id] : null;
    if (pin == null) {
      if (relay['signed'] != true) return {...relay, 'privacy': Privacy.plain};
      return withheld(relay, id is String ? Privacy.notPaired : Privacy.unverified);
    }
    id as String;
    final env = relay['e2ee'];
    if (env is! Map) return withheld(relay, Privacy.unverified);
    final cached = _cache[id];
    Map<String, dynamic> full;
    if (cached != null && cached.$1 == env['epoch'] && cached.$2 == env['seq'] && cached.$3['deviceId'] == id) {
      full = cached.$3;
    } else {
      try {
        final opened = await openHeartbeat(id, pin.keys.ed25519, await keys.loadOrCreate(), (await _loadMarks())[id] ?? (0, 0), relay);
        full = opened.full;
        _cache[id] = (opened.epoch, opened.seq, full);
        await _saveMark(id, (opened.epoch, opened.seq));
      } on EnvelopeError catch (e) {
        return withheld(relay, e.kind == Unverified.notForThisPhone ? Privacy.notTrusted : Privacy.unverified);
      } catch (_) {
        return withheld(relay, Privacy.unverified);
      }
    }
    if (full['deviceId'] != id) return withheld(relay, Privacy.unverified);
    // A relay could keep serving the last box while saying "online": once the
    // PC dates its boxes, an old one means the PC is not reporting.
    final now = _now();
    final sentAt = full['sentAt'];
    if (sentAt is int) _datedBoxes.add(id);
    final fresh = freshBox(sentAt, now.millisecondsSinceEpoch, datedBefore: _datedBoxes.contains(id));
    return merge(relay, full, now: now, fresh: fresh);
  }

  /// The box as the device, with the relay's liveness, command states and
  /// still-open approvals; sessions aged like the relay ages plaintext ones.
  static Map<String, dynamic> merge(Map<String, dynamic> relay, Map<String, dynamic> full, {required DateTime now, bool fresh = true}) {
    final online = relay['online'] == true && fresh;
    final open = {for (final a in (relay['approvals'] is List ? relay['approvals'] as List : const [])) if (a is Map) a['approvalId']};
    final sessions = full['sessions'] is List ? full['sessions'] as List : const [];
    return {
      ...full,
      'deviceId': relay['deviceId'],
      'online': online,
      if (relay.containsKey('lastSeen')) 'lastSeen': relay['lastSeen'],
      'commands': relay['commands'] ?? const [],
      'approvals': [for (final a in (full['approvals'] is List ? full['approvals'] as List : const [])) if (a is Map && open.contains(a['approvalId'])) a],
      'sessions': ageSessions([for (final s in sessions) if (s is Map<String, dynamic>) s], now: now.millisecondsSinceEpoch, deviceOnline: online),
      'signed': true,
      'privacy': Privacy.verified,
    };
  }

  /// A signed PC whose content could not be verified: keep only who it is and
  /// whether it is online; never show the relay's skeleton as if it were real.
  static Map<String, dynamic> withheld(Map<String, dynamic> relay, String privacy) => {
        for (final k in const ['deviceId', 'name', 'platform', 'providers', 'online', 'lastSeen', 'away', 'remoteControl']) if (relay.containsKey(k)) k: relay[k],
        if (!relay.containsKey('providers')) 'providers': const [],
        if (privacy == Privacy.notTrusted) 'trustedPhones': const <String>[] else if (relay.containsKey('trustedPhones')) 'trustedPhones': relay['trustedPhones'],
        // Withheld content is always treated as a signed PC's.
        'signed': true,
        'privacy': privacy,
      };
}

// packages/protocol/src/session-snapshot.mjs ageSessionSnapshot, applied on
// the phone because the relay cannot read sealed sessions.
const _stable = {'idle', 'waiting_approval', 'waiting_input', 'failed', 'interrupted', 'rate_limited', 'completed'};
const staleVisibleMs = 3600000;
int _window(Object? status) => _stable.contains(status) ? 12 * 3600000 : 10 * 60000;

List<Map<String, dynamic>> ageSessions(List<Map<String, dynamic>> rows, {required int now, required bool deviceOnline}) => [
      for (final v in rows)
        if (v['lastObservedAt'] case final int at)
          if ((v['freshness'] == 'observed' && deviceOnline && now - at < _window(v['lastKnownStatus'])) || now - at < staleVisibleMs)
            (!deviceOnline || now - at >= _window(v['lastKnownStatus']) || now - at < -30000 || v['freshness'] == 'stale')
                ? ({...v}..remove('canContinue')..['status'] = 'unknown'..['freshness'] = 'stale')
                : {...v},
    ];
