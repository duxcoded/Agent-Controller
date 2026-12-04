// Remote desktop (docs/remote-desktop/10 and 12): the phone's side of the
// session binding. A port of native/agent/src/desk.rs (check_sdp,
// bind_message, verify_answer), tested against tests/fixtures/desk-vectors.json.
//
// The phone's keys stay in Dart: native code makes the offer, Dart signs the
// desk.open, checks the PC's signed answer here, and only then hands the
// answer to native code, whose WebRTC stack refuses a DTLS certificate that
// does not match the fingerprint in that answer.
import 'dart:convert';
import 'dart:typed_data';

import 'e2ee.dart';

const deskBindLabel = 'pygg-sync desk-bind v1';
const deskProto = 1;
/// A desk.open may live at most this long (the PC refuses longer).
const deskOpenLifetimeMs = 30000;
/// Session length in the internal trial (the PC cuts it then).
const deskSessionMs = 3600000;
const deskMaxSdp = 12 * 1024;
/// Reasons the PC may give (sealed and signed).
const deskErrors = {'disabled', 'not_allowed', 'busy', 'failed', 'expired'};

enum DeskSide { offer, answer }

class DeskSdp {
  const DeskSdp(this.fingerprint, this.ufrag);
  final Uint8List fingerprint;
  final String ufrag;
}

class DeskSdpError implements Exception {
  const DeskSdpError(this.reason);
  final String reason;
  @override
  String toString() => 'DeskSdpError($reason)';
}

/// The PC refused, with a reason it signed.
class DeskRefused implements Exception {
  const DeskRefused(this.reason);
  final String reason;
  @override
  String toString() => 'DeskRefused($reason)';
}

/// The answer is not a valid, signed answer to the request this phone sent.
class DeskBadAnswer implements Exception {
  const DeskBadAnswer(this.reason);
  final String reason;
  @override
  String toString() => 'DeskBadAnswer($reason)';
}

bool _alnum(int c) => (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);

/// The same strict reading as the PC (round 9 item 2, round 11 item 2): one
/// BUNDLE of exactly two sections, video (H.264/RTX, the side's direction)
/// and one active SCTP data channel section; ICE credentials, fingerprint and
/// DTLS role once per section and equal in both.
DeskSdp checkDeskSdp(String text, DeskSide side) {
  if (text.isEmpty || text.length > deskMaxSdp) throw const DeskSdpError('size');
  for (final c in text.codeUnits) {
    if (!(c == 13 || c == 10 || (c >= 0x20 && c < 0x7f))) throw const DeskSdpError('characters');
  }
  final lines = [for (final l in text.split('\n')) l.endsWith('\r') ? l.substring(0, l.length - 1) : l]..removeWhere((l) => l.isEmpty);
  if (lines.isEmpty || lines.first != 'v=0') throw const DeskSdpError('version');
  final sections = <List<String>>[[]];
  for (final l in lines) {
    if (l.startsWith('m=')) {
      sections.add([l]);
    } else {
      sections.last.add(l);
    }
  }
  final session = sections.first;
  final media = sections.sublist(1);
  bool isVideo(List<String> s) => s.first.startsWith('m=video ');
  bool isApp(List<String> s) {
    final p = s.first.split(' ');
    // Port: 1-5 ASCII digits, 1..65535, as the PC reads it (Codex round 12, item 9).
    final digits = p.length == 4 && RegExp(r'^[0-9]{1,5}$').hasMatch(p[1]);
    final port = digits ? int.parse(p[1]) : 0;
    return p.length == 4 && p[0] == 'm=application' && port >= 1 && port <= 65535 && p[2] == 'UDP/DTLS/SCTP' && p[3] == 'webrtc-datachannel';
  }
  if (media.length != 2 || media.where(isVideo).length != 1 || media.where(isApp).length != 1) throw const DeskSdpError('media');
  final video = media.firstWhere(isVideo), app = media.firstWhere(isApp);
  const perSection = ['a=fingerprint:', 'a=ice-ufrag:', 'a=ice-pwd:', 'a=setup:', 'a=mid:', 'a=sctp', 'a=rtpmap:', 'a=sendrecv', 'a=sendonly', 'a=recvonly', 'a=inactive'];
  if (session.any((l) => perSection.any(l.startsWith))) throw const DeskSdpError('attribute');
  if (lines.any((l) => l.startsWith('a=sctpmap') || (l.startsWith('a=ice-options:') && l.contains('renomination')))) throw const DeskSdpError('attribute');
  String? one(List<String> s, String prefix) {
    final v = [for (final l in s) if (l.startsWith(prefix)) l.substring(prefix.length)];
    return v.length == 1 ? v.first : null;
  }
  final mids = <String>[];
  String? fp, ufrag, pwd, setup;
  for (final s in media) {
    final m = one(s, 'a=mid:');
    if (m == null) throw const DeskSdpError('bundle');
    mids.add(m);
    final f = one(s, 'a=fingerprint:');
    if (f == null) throw const DeskSdpError('fingerprint');
    final u = one(s, 'a=ice-ufrag:'), p = one(s, 'a=ice-pwd:');
    if (u == null || p == null) throw const DeskSdpError('ice');
    final st = one(s, 'a=setup:');
    if (st == null) throw const DeskSdpError('setup');
    if (fp != null && fp != f) throw const DeskSdpError('fingerprint');
    if ((ufrag != null && ufrag != u) || (pwd != null && pwd != p)) throw const DeskSdpError('ice');
    if (setup != null && setup != st) throw const DeskSdpError('setup');
    fp = f;
    ufrag = u;
    pwd = p;
    setup = st;
  }
  final groups = [for (final l in session) if (l.startsWith('a=group:')) l.substring(8)];
  if (groups.length != 1) throw const DeskSdpError('bundle');
  final g = groups.first.split(' ');
  if (g.first != 'BUNDLE' || g.length != 3 || mids[0] == mids[1] || !mids.every((m) => g.sublist(1).contains(m))) throw const DeskSdpError('bundle');
  var h264 = false;
  for (final l in video) {
    if (l.startsWith('a=rtpmap:')) {
      final r = l.substring(9);
      final sp = r.indexOf(' ');
      final name = (sp < 0 ? '' : r.substring(sp + 1)).split('/').first.toUpperCase();
      if (name == 'H264') {
        h264 = true;
      } else if (name != 'RTX') {
        throw const DeskSdpError('codec');
      }
    }
    if (l.startsWith('a=sctp')) throw const DeskSdpError('attribute');
  }
  if (!h264) throw const DeskSdpError('codec');
  const dirNames = {'a=sendrecv', 'a=sendonly', 'a=recvonly', 'a=inactive'};
  final dirs = [for (final l in video) if (dirNames.contains(l)) l.substring(2)];
  final want = side == DeskSide.offer ? 'recvonly' : 'sendonly';
  if (dirs.length != 1 || dirs.first != want) throw const DeskSdpError('direction');
  if (app.where((l) => l.startsWith('a=sctp-port:')).length != 1) throw const DeskSdpError('attribute');
  if (app.any((l) => l.startsWith('a=rtpmap:') || dirNames.contains(l))) throw const DeskSdpError('attribute');
  final okSetup = side == DeskSide.offer ? {'actpass', 'active', 'passive'} : {'active', 'passive'};
  if (!okSetup.contains(setup)) throw const DeskSdpError('setup');
  final u = ufrag!;
  if (u.length < 4 || u.length > 256 || !u.codeUnits.every((c) => _alnum(c) || c == 0x2b || c == 0x2f)) throw const DeskSdpError('ice');
  final f = fp!;
  final sp = f.indexOf(' ');
  if (sp < 0 || f.substring(0, sp).toLowerCase() != 'sha-256') throw const DeskSdpError('fingerprint');
  final parts = f.substring(sp + 1).trim().split(':');
  if (parts.length != 32) throw const DeskSdpError('fingerprint');
  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    if (!RegExp(r'^[0-9A-Fa-f]{2}$').hasMatch(parts[i])) throw const DeskSdpError('fingerprint');
    out[i] = int.parse(parts[i], radix: 16);
  }
  return DeskSdp(out, u);
}

/// Canonical UUID only (lowercase, hyphenated), as the PC requires.
Uint8List? canonicalUuidBytes(String id) {
  if (!RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$').hasMatch(id)) return null;
  return hexBytes(id.replaceAll('-', ''));
}

Uint8List _u32(int v) => Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.big);
Uint8List _i64(int v) => Uint8List(8)..buffer.asByteData().setInt64(0, v, Endian.big);

/// T (round 9): frame() fields, UUIDs as 16 raw bytes, times as i64
/// big-endian unix ms, proto as u32 big-endian, perm as ASCII.
Future<Uint8List> deskBindMessage({
  required String deviceId,
  required String sessionId,
  required String commandId,
  required List<int> phoneEd25519,
  required List<int> pcEd25519,
  required String perm,
  required int expiresAt,
  required String offer,
  required String answer,
}) async {
  final d = canonicalUuidBytes(deviceId), s = canonicalUuidBytes(sessionId), c = canonicalUuidBytes(commandId);
  if (d == null || s == null || c == null || phoneEd25519.length != 32 || pcEd25519.length != 32) throw const DeskBadAnswer('shape');
  final o = checkDeskSdp(offer, DeskSide.offer);
  final a = checkDeskSdp(answer, DeskSide.answer);
  return frame(deskBindLabel, [
    _u32(deskProto), d, s, c, phoneEd25519, pcEd25519, ascii.encode(perm), _i64(expiresAt),
    await sha256(utf8.encode(offer)), await sha256(utf8.encode(answer)), o.fingerprint, a.fingerprint,
    ascii.encode(o.ufrag), ascii.encode(a.ufrag),
  ]);
}

/// Checks an opened reply (after `openReply`) against the request this phone
/// sent. Returns the answer SDP to hand to native code; throws [DeskRefused]
/// with the PC's signed reason, or [DeskBadAnswer].
Future<String> verifyDeskAnswer({
  required String deviceId,
  required List<int> pcEd25519,
  required List<int> phoneEd25519,
  required String commandId,
  required String sessionId,
  required String perm,
  required String offer,
  required Map<String, dynamic> body,
  required int now,
}) async {
  final error = body['error'];
  if (error is String) {
    if (body['proto'] == deskProto && body['sessionId'] == sessionId && deskErrors.contains(error)) throw DeskRefused(error);
    throw const DeskBadAnswer('reply');
  }
  if (body['proto'] != deskProto || body['sessionId'] != sessionId) throw const DeskBadAnswer('reply');
  final got = body['perm'];
  if (got is! String || (got != 'view' && got != 'control')) throw const DeskBadAnswer('reply');
  // Never wider than asked for.
  if (perm == 'view' && got != 'view') throw const DeskBadAnswer('reply');
  final expiresAt = body['expiresAt'];
  if (expiresAt is! int || expiresAt <= now || expiresAt > now + deskSessionMs + 120000) throw const DeskBadAnswer('reply');
  final answer = body['answer'];
  final sigText = body['bindSig'];
  if (answer is! String || sigText is! String) throw const DeskBadAnswer('reply');
  final Uint8List sig;
  try {
    sig = base64Url.decode(base64Url.normalize(sigText));
  } catch (_) {
    throw const DeskBadAnswer('reply');
  }
  final Uint8List msg;
  try {
    msg = await deskBindMessage(deviceId: deviceId, sessionId: sessionId, commandId: commandId, phoneEd25519: phoneEd25519,
        pcEd25519: pcEd25519, perm: got, expiresAt: expiresAt, offer: offer, answer: answer);
  } on DeskSdpError {
    throw const DeskBadAnswer('sdp');
  }
  try {
    await verify(pcEd25519, msg, sig);
  } catch (_) {
    throw const DeskBadAnswer('signature');
  }
  return answer;
}
