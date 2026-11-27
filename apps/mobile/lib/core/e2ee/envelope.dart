/// docs/51 step 4, phone side (mirrors `native/agent/src/envelope.rs`
/// `open_heartbeat` / `open_reply`): what a PC that requires signed commands
/// sends is signed by that PC and readable only by its trusted phones. The
/// phone shows only what it could verify and open.
library;

import 'dart:convert';
import 'dart:typed_data';
import 'e2ee.dart';
import 'pairing.dart' show uuidBytes, unb64;

/// Why a heartbeat or reply could not be used.
enum Unverified { shape, signature, notForThisPhone, replay, decrypt }

class EnvelopeError implements Exception {
  const EnvelopeError(this.kind);
  final Unverified kind;
  @override
  String toString() => 'EnvelopeError(${kind.name})';
}

class OpenedHeartbeat {
  const OpenedHeartbeat(this.epoch, this.seq, this.full);
  final int epoch, seq;
  /// The whole heartbeat exactly as the PC built it.
  final Map<String, dynamic> full;
}

Uint8List _u64(int v) => Uint8List(8)..buffer.asByteData().setUint64(0, v, Endian.big);

Uint8List _wrapInfo(List<int> d, int epoch, List<int> id) => frame('pygg-sync wrap v1', [d, _u64(epoch), id]);
Uint8List _boxAad(List<int> d, int epoch, int seq) => frame('pygg-sync hb v1', [d, _u64(epoch), _u64(seq)]);
Uint8List _keysFrame(List<(Uint8List, Uint8List)> keys) =>
    frame('pygg-sync hb-keys v1', [for (final (id, ct) in keys) ...[id, ct]]);

/// This phone's 8-byte id in a heartbeat's `keys` (same as its short id in
/// `trustedPhones`).
Future<Uint8List> phoneId8(PublicKeys phone) async => Uint8List.fromList((await sha256(phone.ed25519)).sublist(0, 8));

Uint8List _b64(Object? v) {
  if (v is! String) throw const EnvelopeError(Unverified.shape);
  try {
    return unb64(v);
  } on FormatException {
    throw const EnvelopeError(Unverified.shape);
  }
}

int _u64Of(Object? v) => v is int && v >= 0 ? v : throw const EnvelopeError(Unverified.shape);

Map<String, dynamic> _json(List<int> padded) {
  try {
    final v = jsonDecode(utf8.decode(unpad(padded)));
    if (v is Map<String, dynamic>) return v;
  } catch (_) {}
  throw const EnvelopeError(Unverified.decrypt);
}

/// Verifies with the PINNED PC key, checks (epoch, seq) against [highWater]
/// (equal is fine: the relay serves the same heartbeat again), unwraps this
/// phone's content key and opens the box.
Future<OpenedHeartbeat> openHeartbeat(String deviceId, List<int> pcEd25519, E2eeKeys phone, (int, int) highWater, Map<String, dynamic> hb) async {
  final env = hb['e2ee'];
  final d = uuidBytes(deviceId);
  if (env is! Map || d == null) throw const EnvelopeError(Unverified.shape);
  final epoch = _u64Of(env['epoch']), seq = _u64Of(env['seq']);
  final rawKeys = env['keys'];
  if (rawKeys is! List || rawKeys.length > 64) throw const EnvelopeError(Unverified.shape);
  final keys = <(Uint8List, Uint8List)>[];
  for (final k in rawKeys) {
    if (k is! Map || k['id'] is! String || !RegExp(r'^[0-9a-f]{16}$').hasMatch(k['id'] as String)) throw const EnvelopeError(Unverified.shape);
    keys.add((hexBytes(k['id'] as String), _b64(k['ct'])));
  }
  final boxed = _b64(env['box']), sig = _b64(env['sig']);
  final message = frame('pygg-sync hb-sig v1', [d, _u64(epoch), _u64(seq), await sha256(_keysFrame(keys)), await sha256(boxed)]);
  try {
    await verify(pcEd25519, message, sig);
  } catch (_) {
    throw const EnvelopeError(Unverified.signature);
  }
  final (hwEpoch, hwSeq) = highWater;
  if (epoch < hwEpoch || (epoch == hwEpoch && seq < hwSeq)) throw const EnvelopeError(Unverified.replay);
  final me = await phoneId8(await phone.public());
  Uint8List? ct;
  for (final (id, c) in keys) {
    if (hexString(id) == hexString(me)) ct = c;
  }
  if (ct == null) throw const EnvelopeError(Unverified.notForThisPhone);
  final Uint8List key;
  final Uint8List padded;
  try {
    key = await phone.open(_wrapInfo(d, epoch, me), const [], ct);
    if (key.length != 16) throw const EnvelopeError(Unverified.decrypt);
    padded = await openBox(key, epoch, seq, _boxAad(d, epoch, seq), boxed);
  } on EnvelopeError {
    rethrow;
  } catch (_) {
    throw const EnvelopeError(Unverified.decrypt);
  }
  return OpenedHeartbeat(epoch, seq, _json(padded));
}

/// A chat or diff reply sealed to this phone: verify the PC's signature,
/// then open it. The result is the old plaintext body.
/// [commandId] is the request this phone polled for: a reply sealed for
/// another (older) request is refused even though it carries a valid
/// signature.
Future<Map<String, dynamic>> openReply(String deviceId, List<int> pcEd25519, E2eeKeys phone, Map<String, dynamic> v, {required String commandId}) async {
  if (v['commandId'] != commandId) throw const EnvelopeError(Unverified.shape);
  final d = uuidBytes(deviceId), c = uuidBytes(commandId);
  if (d == null || c == null) throw const EnvelopeError(Unverified.shape);
  final sealed = _b64(v['sealed']), sig = _b64(v['sig']);
  final me = (await phone.public()).ed25519;
  try {
    await verify(pcEd25519, frame('pygg-sync reply-sig v1', [d, c, me, await sha256(sealed)]), sig);
  } catch (_) {
    throw const EnvelopeError(Unverified.signature);
  }
  final Uint8List padded;
  try {
    padded = await phone.open(frame('pygg-sync reply v1', [d, c, me]), const [], sealed);
  } catch (_) {
    throw const EnvelopeError(Unverified.decrypt);
  }
  return _json(padded);
}
