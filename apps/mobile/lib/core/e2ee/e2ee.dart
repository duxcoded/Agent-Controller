/// Pygg Sync end-to-end encryption core, mirroring `native/e2ee/src/lib.rs`
/// function by function (docs/51-e2ee-design.md, step 1).
///
/// - [frame]: the only byte encoding that is ever signed, MACed or used as
///   AAD/info: a label followed by length-prefixed fields. No JSON.
/// - [Hpke]: RFC 9180 base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256,
///   AES-128-GCM (suite 0x0020/0x0001/0x0001), single-shot seal/open.
/// - [E2eeKeys.sign] / [verify]: Ed25519, strict.
/// - [pairMac] / [pairMacOk]: HMAC-SHA256 keyed from the QR secret.
/// - [sealBox] / [openBox]: AES-128-GCM under an epoch content key.
/// - [pad] / [unpad], [fingerprint].
///
/// Primitives come from `package:cryptography`; only the RFC constructions
/// around them (HKDF steps, HPKE labels, framing) are written here.
/// Errors never say which check failed beyond a coarse [E2eeErrorKind].
library;

import 'dart:convert';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

enum E2eeErrorKind { key, open, signature, input }

class E2eeError implements Exception {
  const E2eeError(this.kind);
  final E2eeErrorKind kind;
  @override
  bool operator ==(Object other) => other is E2eeError && other.kind == kind;
  @override
  int get hashCode => kind.hashCode;
  @override
  String toString() => switch (kind) {
        E2eeErrorKind.key => 'invalid key',
        E2eeErrorKind.open => 'decryption failed',
        E2eeErrorKind.signature => 'signature invalid',
        E2eeErrorKind.input => 'invalid input',
      };
}

Uint8List _cat(List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

Uint8List _u32(int v) => Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.big);
Uint8List _u64(int v) {
  final out = Uint8List(8);
  // Dart ints are 64-bit; write the two halves so values above 2^53 stay exact.
  out.buffer.asByteData()
    ..setUint32(0, (v >> 32) & 0xffffffff, Endian.big)
    ..setUint32(4, v & 0xffffffff, Endian.big);
  return out;
}

/// `u32be(len(label)) | label | for each field: u32be(len) | bytes`.
/// Labels are fixed strings such as `"pygg-sync cmd-sig v1"`.
Uint8List frame(String label, List<List<int>> fields) {
  final b = BytesBuilder(copy: false);
  for (final part in [utf8.encode(label), ...fields]) {
    if (part.length > 0xffffffff) throw const E2eeError(E2eeErrorKind.input);
    b
      ..add(_u32(part.length))
      ..add(part);
  }
  return b.toBytes();
}

final _sha256 = Sha256();
final _hmac = Hmac.sha256();
final _aes = AesGcm.with128bits();
final _x25519 = X25519();
final _ed25519 = Ed25519();

Future<Uint8List> sha256(List<int> data) async => Uint8List.fromList((await _sha256.hash(data)).bytes);

Future<Uint8List> _hmacBytes(List<int> key, List<int> data) async =>
    Uint8List.fromList((await _hmac.calculateMac(data, secretKey: SecretKey(key))).bytes);

/// RFC 5869 extract. An empty salt is the same as HashLen zero bytes for HMAC.
Future<Uint8List> hkdfExtract(List<int> salt, List<int> ikm) => _hmacBytes(salt, ikm);

/// RFC 5869 expand.
Future<Uint8List> hkdfExpand(List<int> prk, List<int> info, int length) async {
  if (length > 255 * 32) throw const E2eeError(E2eeErrorKind.input);
  final out = BytesBuilder(copy: false);
  var t = <int>[];
  for (var i = 1; out.length < length; i++) {
    t = await _hmacBytes(prk, [...t, ...info, i]);
    out.add(t);
  }
  return Uint8List.fromList(out.toBytes().sublist(0, length));
}

Future<Uint8List> _aesSeal(List<int> key, List<int> nonce, List<int> aad, List<int> pt) async {
  final box = await _aes.encrypt(pt, secretKey: SecretKey(key), nonce: nonce, aad: aad);
  return _cat([box.cipherText, box.mac.bytes]);
}

Future<Uint8List> _aesOpen(List<int> key, List<int> nonce, List<int> aad, List<int> ct) async {
  if (ct.length < 16) throw const E2eeError(E2eeErrorKind.open);
  try {
    final pt = await _aes.decrypt(
      SecretBox(ct.sublist(0, ct.length - 16), nonce: nonce, mac: Mac(ct.sublist(ct.length - 16))),
      secretKey: SecretKey(key),
      aad: aad,
    );
    return Uint8List.fromList(pt);
  } on SecretBoxAuthenticationError {
    throw const E2eeError(E2eeErrorKind.open);
  }
}

/// X25519 public key for a 32-byte private key.
Future<Uint8List> x25519Public(List<int> secret) async {
  final kp = await _x25519.newKeyPairFromSeed(secret);
  return Uint8List.fromList((await kp.extractPublicKey()).bytes);
}

/// RFC 9180 §4–§5, base mode only. Names follow the RFC.
abstract final class Hpke {
  static const kemId = 0x0020, kdfId = 0x0001, aeadId = 0x0001;
  static const nEnc = 32;
  static const _nK = 16, _nN = 12, _nSecret = 32;
  static final _kemSuite = _cat([ascii.encode('KEM'), [kemId >> 8, kemId & 0xff]]);
  static final _hpkeSuite = _cat([ascii.encode('HPKE'), [kemId >> 8, kemId & 0xff, kdfId >> 8, kdfId & 0xff, aeadId >> 8, aeadId & 0xff]]);
  static final _v1 = ascii.encode('HPKE-v1');

  static Future<Uint8List> labeledExtract(List<int> suite, List<int> salt, String label, List<int> ikm) =>
      hkdfExtract(salt, _cat([_v1, suite, ascii.encode(label), ikm]));

  static Future<Uint8List> labeledExpand(List<int> suite, List<int> prk, String label, List<int> info, int len) {
    if (len > 0xffff) throw const E2eeError(E2eeErrorKind.input);
    return hkdfExpand(prk, _cat([[len >> 8, len & 0xff], _v1, suite, ascii.encode(label), info]), len);
  }

  /// RFC 9180 §7.1.3 for X25519: deterministic key pair from input keying
  /// material. Returns (secret, public).
  static Future<(Uint8List, Uint8List)> deriveKeyPair(List<int> ikm) async {
    final prk = await labeledExtract(_kemSuite, const [], 'dkp_prk', ikm);
    final sk = await labeledExpand(_kemSuite, prk, 'sk', const [], 32);
    return (sk, await x25519Public(sk));
  }

  static Future<Uint8List> _extractAndExpand(List<int> dh, List<int> kemContext) async {
    final prk = await labeledExtract(_kemSuite, const [], 'eae_prk', dh);
    return labeledExpand(_kemSuite, prk, 'shared_secret', kemContext, _nSecret);
  }

  static Future<Uint8List> _dh(List<int> sk, List<int> pk) async {
    if (pk.length != 32) throw const E2eeError(E2eeErrorKind.input);
    final kp = await _x25519.newKeyPairFromSeed(sk);
    final shared = await _x25519.sharedSecretKey(keyPair: kp, remotePublicKey: SimplePublicKey(pk, type: KeyPairType.x25519));
    final bytes = Uint8List.fromList(await shared.extractBytes());
    // All-zero output means a low-order public key (RFC 9180 §7.1.4).
    if (bytes.every((b) => b == 0)) throw const E2eeError(E2eeErrorKind.key);
    return bytes;
  }

  /// Key and base nonce for mode_base with no PSK (§5.1).
  static Future<HpkeContext> keySchedule(List<int> sharedSecret, List<int> info) async {
    final s = _hpkeSuite;
    final pskIdHash = await labeledExtract(s, const [], 'psk_id_hash', const []);
    final infoHash = await labeledExtract(s, const [], 'info_hash', info);
    final context = _cat([[0], pskIdHash, infoHash]);
    final secret = await labeledExtract(s, sharedSecret, 'secret', const []);
    return HpkeContext._(
      await labeledExpand(s, secret, 'key', context, _nK),
      await labeledExpand(s, secret, 'base_nonce', context, _nN),
      await labeledExpand(s, secret, 'exp', context, 32),
    );
  }

  /// Encap with a given ephemeral secret (tests use the RFC vector's skEm).
  /// Returns (enc, context, shared secret).
  static Future<(Uint8List, HpkeContext, Uint8List)> setupBaseSWith(List<int> pkR, List<int> info, List<int> skE) async {
    final enc = await x25519Public(skE);
    final dh = await _dh(skE, pkR);
    final shared = await _extractAndExpand(dh, _cat([enc, pkR]));
    return (enc, await keySchedule(shared, info), shared);
  }

  static Future<HpkeContext> setupBaseR(List<int> enc, List<int> skR, List<int> info) async {
    if (enc.length != nEnc) throw const E2eeError(E2eeErrorKind.input);
    final dh = await _dh(skR, enc);
    final pkR = await x25519Public(skR);
    return keySchedule(await _extractAndExpand(dh, _cat([enc, pkR])), info);
  }

  /// Single-shot seal: returns `enc | ciphertext`.
  static Future<Uint8List> seal(List<int> pkR, List<int> info, List<int> aad, List<int> pt) async {
    final skE = await (await _x25519.newKeyPair()).extractPrivateKeyBytes();
    final (enc, ctx, _) = await setupBaseSWith(pkR, info, skE);
    return _cat([enc, await ctx.seal(0, aad, pt)]);
  }

  /// Single-shot open of `enc | ciphertext`.
  static Future<Uint8List> open(List<int> skR, List<int> info, List<int> aad, List<int> sealed) async {
    if (sealed.length < nEnc + 16) throw const E2eeError(E2eeErrorKind.input);
    final ctx = await setupBaseR(sealed.sublist(0, nEnc), skR, info);
    return ctx.open(0, aad, sealed.sublist(nEnc));
  }
}

class HpkeContext {
  HpkeContext._(this.key, this.baseNonce, this.exporterSecret);
  final Uint8List key, baseNonce, exporterSecret;

  Uint8List _nonce(int seq) {
    final n = Uint8List.fromList(baseNonce);
    final s = _u64(seq);
    for (var i = 0; i < 8; i++) {
      n[n.length - 8 + i] ^= s[i];
    }
    return n;
  }

  Future<Uint8List> seal(int seq, List<int> aad, List<int> pt) => _aesSeal(key, _nonce(seq), aad, pt);
  Future<Uint8List> open(int seq, List<int> aad, List<int> ct) => _aesOpen(key, _nonce(seq), aad, ct);

  /// §5.3 secret export.
  Future<Uint8List> export(List<int> exporterContext, int len) =>
      Hpke.labeledExpand(Hpke._hpkeSuite, exporterSecret, 'sec', exporterContext, len);
}

class PublicKeys {
  const PublicKeys(this.x25519, this.ed25519);
  final Uint8List x25519, ed25519;
  @override
  bool operator ==(Object other) => other is PublicKeys && _eq(other.x25519, x25519) && _eq(other.ed25519, ed25519);
  @override
  int get hashCode => Object.hash(Object.hashAll(x25519), Object.hashAll(ed25519));
}

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// An install's keys: X25519 (receive) and Ed25519 (sign). Kept in the OS
/// vault by [E2eeKeyStore].
class E2eeKeys {
  E2eeKeys._(this._x25519, this._ed25519Seed);
  final Uint8List _x25519, _ed25519Seed;

  static Future<E2eeKeys> generate() async {
    final x = await (await X25519().newKeyPair()).extractPrivateKeyBytes();
    final e = await (await _ed25519.newKeyPair()).extractPrivateKeyBytes();
    return E2eeKeys._(Uint8List.fromList(x), Uint8List.fromList(e));
  }

  /// 64 bytes: X25519 secret | Ed25519 seed (for the vault).
  Uint8List toBytes() => _cat([_x25519, _ed25519Seed]);

  static E2eeKeys fromBytes(List<int> b) {
    if (b.length != 64) throw const E2eeError(E2eeErrorKind.key);
    return E2eeKeys._(Uint8List.fromList(b.sublist(0, 32)), Uint8List.fromList(b.sublist(32)));
  }

  Future<PublicKeys> public() async {
    final ed = await (await _ed25519.newKeyPairFromSeed(_ed25519Seed)).extractPublicKey();
    return PublicKeys(await x25519Public(_x25519), Uint8List.fromList(ed.bytes));
  }

  Future<Uint8List> sign(List<int> message) async {
    final sig = await _ed25519.sign(message, keyPair: await _ed25519.newKeyPairFromSeed(_ed25519Seed));
    return Uint8List.fromList(sig.bytes);
  }

  Future<Uint8List> open(List<int> info, List<int> aad, List<int> sealed) => Hpke.open(_x25519, info, aad, sealed);
}

// Encodings of the small-order Ed25519 points (and their sign-bit twins),
// which `ed25519_dalek::verify_strict` refuses as keys and as R.
const _smallOrderHex = [
  '0100000000000000000000000000000000000000000000000000000000000000',
  '0100000000000000000000000000000000000000000000000000000000000080',
  '0000000000000000000000000000000000000000000000000000000000000000',
  '0000000000000000000000000000000000000000000000000000000000000080',
  'ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f',
  'ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
  '26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05',
  '26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85',
  'c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a',
  'c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa',
];
final _smallOrder = [for (final h in _smallOrderHex) hexBytes(h)];
final _p = (BigInt.one << 255) - BigInt.from(19);

/// Rejects non-canonical (y ≥ p) and small-order point encodings.
bool _weakPoint(List<int> enc) {
  final y = BigInt.parse(hexString(Uint8List.fromList(enc.reversed.toList())), radix: 16) & ((BigInt.one << 255) - BigInt.one);
  if (y >= _p) return true;
  return _smallOrder.any((s) => _eq(s, enc));
}

/// Strict Ed25519 verification: rejects small-order or non-canonical keys
/// and R, and S ≥ L (the library checks S).
Future<void> verify(List<int> public, List<int> message, List<int> signature) async {
  if (public.length != 32 || _weakPoint(public)) throw const E2eeError(E2eeErrorKind.key);
  if (signature.length != 64 || _weakPoint(signature.sublist(0, 32))) throw const E2eeError(E2eeErrorKind.signature);
  final ok = await _ed25519.verify(message, signature: Signature(signature, publicKey: SimplePublicKey(public, type: KeyPairType.ed25519)));
  if (!ok) throw const E2eeError(E2eeErrorKind.signature);
}

final _pairInfo = ascii.encode('pygg-sync pair v1');
Future<Uint8List> _pairKey(List<int> secret) async => hkdfExpand(await hkdfExtract(const [], secret), _pairInfo, 32);

/// HMAC-SHA256 over the pairing transcript with a key derived from the QR secret.
Future<Uint8List> pairMac(List<int> secret, List<int> transcript) async => _hmacBytes(await _pairKey(secret), transcript);

/// Constant-time MAC check.
Future<bool> pairMacOk(List<int> secret, List<int> transcript, List<int> tag) async =>
    _eq(await pairMac(secret, transcript), tag);

/// A fresh random 16-byte epoch content key.
Future<Uint8List> contentKey() async => Uint8List.fromList(await (await _aes.newSecretKey()).extractBytes());

/// Box nonce: u32be(epoch low bits) | u64be(seq). Unique while (epoch, seq)
/// never repeats under one content key.
Uint8List _boxNonce(int epoch, int seq) => _cat([_u32(epoch & 0xffffffff), _u64(seq)]);

Future<Uint8List> sealBox(List<int> key, int epoch, int seq, List<int> aad, List<int> pt) {
  if (key.length != 16) throw const E2eeError(E2eeErrorKind.key);
  return _aesSeal(key, _boxNonce(epoch, seq), aad, pt);
}

Future<Uint8List> openBox(List<int> key, int epoch, int seq, List<int> aad, List<int> ct) {
  if (key.length != 16) throw const E2eeError(E2eeErrorKind.key);
  return _aesOpen(key, _boxNonce(epoch, seq), aad, ct);
}

/// Pads to a multiple of `bucket` with the ISO/IEC 7816-4 scheme (0x80 then zeros).
Uint8List pad(List<int> data, int bucket) {
  final out = [...data, 0x80];
  while (out.length % bucket != 0) {
    out.add(0);
  }
  return Uint8List.fromList(out);
}

Uint8List unpad(List<int> data) {
  final end = data.lastIndexWhere((b) => b != 0);
  if (end < 0 || data[end] != 0x80) throw const E2eeError(E2eeErrorKind.input);
  return Uint8List.fromList(data.sublist(0, end));
}

/// What users compare: SHA-256(x25519 | ed25519), first 9 bytes as a number,
/// 4 groups of 5 digits.
Future<String> fingerprint(PublicKeys public) async {
  final h = await sha256(_cat([public.x25519, public.ed25519]));
  var n = BigInt.zero;
  for (final b in h.sublist(0, 9)) {
    n = (n << 8) | BigInt.from(b);
  }
  final digits = (n % BigInt.from(10).pow(20)).toString().padLeft(20, '0');
  return [for (var i = 0; i < 20; i += 5) digits.substring(i, i + 5)].join(' ');
}

Uint8List hexBytes(String hex) =>
    Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
String hexString(List<int> bytes) => [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

/// Inverse of [frame]: checks the label and returns exactly `count` fields.
List<Uint8List> unframe(String label, List<int> data, int count) {
  final parts = <Uint8List>[];
  var i = 0;
  while (i < data.length) {
    if (data.length - i < 4 || parts.length > count) throw const E2eeError(E2eeErrorKind.input);
    final len = ByteData.sublistView(Uint8List.fromList(data.sublist(i, i + 4))).getUint32(0, Endian.big);
    i += 4;
    if (data.length - i < len) throw const E2eeError(E2eeErrorKind.input);
    parts.add(Uint8List.fromList(data.sublist(i, i + len)));
    i += len;
  }
  if (parts.length != count + 1 || !_eq(parts[0], utf8.encode(label))) throw const E2eeError(E2eeErrorKind.input);
  return parts.sublist(1);
}
