/// Face-to-face pairing, phone side (docs/51 §3), mirroring
/// `native/agent/src/pairing.rs`:
///
/// 1. The desktop app shows a QR: version, deviceId, the PC's X25519 and
///    Ed25519 keys, a one-time secret, a nonce and an expiry.
/// 2. [PairOffer.scan] reads it and the phone pins the PC's keys.
/// 3. [pairRequest] seals this phone's name and keys to the PC, adds a MAC
///    with the QR secret over the whole transcript and this phone's
///    signature, and the phone posts it to the relay's pairing mailbox.
/// 4. Nothing is trusted on the PC until the user clicks Add there.
library;

import '../relay_clock.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'e2ee.dart';

const pairQrPrefix = 'pygg-sync:pair:1:';
/// QR v2 (one-QR onboarding): the v1 fields, then a one-time relay code and
/// the relay origin, so a phone that is not connected yet connects and pairs
/// from one scan. The pairing protocol (transcript, MAC, signature) is v1.
const pairQr2Prefix = 'pygg-sync:pair:2:';
const _version = 1;
const maxPhoneName = 64;

/// The one-time relay code and relay origin a v2 QR carries.
class RelayInvite {
  const RelayInvite({required this.origin, required this.code});
  /// `https://host[:port]`, no trailing slash.
  final String origin;
  /// 64 lowercase hex characters, as `POST /v1/pairing/claim` takes it.
  final String code;
}

/// Same rule as the PC (`valid_origin` in native/agent/src/pairing.rs).
bool _validInviteOrigin(String o) =>
    o.length <= 200 && o.length > 8 && o.startsWith('https://') && !o.endsWith('/') && RegExp(r'^[A-Za-z0-9.:\-]+$').hasMatch(o.substring(8));

/// The fields of a pairing QR, as the phone reads them.
class PairOffer {
  const PairOffer({required this.device, required this.pc, required this.secret, required this.nonce, required this.expires, this.relay});
  final Uint8List device, secret, nonce;
  /// Set for a v2 QR: how to reach and log in to the PC's relay.
  final RelayInvite? relay;
  final PublicKeys pc;
  /// Milliseconds since the epoch.
  final int expires;

  String get deviceId => uuidString(device);
  bool expired({DateTime? now}) => (now ?? RelayClock.now()).millisecondsSinceEpoch >= expires;

  /// `pygg-sync:pair:1:` + base64url(version | device 16 | x25519 32 |
  /// ed25519 32 | secret 32 | nonce 16 | expires i64be), or
  /// `pygg-sync:pair:2:` + the same with version 2, then relay code 32 and the
  /// relay origin (UTF-8). Null for anything else.
  static PairOffer? scan(String? text) {
    if (text == null || text.length > 1024) return null;
    final v2 = text.startsWith(pairQr2Prefix);
    if (!v2 && !text.startsWith(pairQrPrefix)) return null;
    final Uint8List b;
    try {
      b = unb64(text.substring(pairQrPrefix.length));
    } on FormatException {
      return null;
    }
    const base = 1 + 16 + 32 + 32 + 32 + 16 + 8;
    if (b.length < base || b[0] != (v2 ? 2 : _version) || (!v2 && b.length != base)) return null;
    Uint8List take(int from, int len) => Uint8List.fromList(b.sublist(from, from + len));
    RelayInvite? relay;
    if (v2) {
      if (b.length < base + 32 + 9) return null;
      final String origin;
      try {
        origin = utf8.decode(b.sublist(base + 32));
      } on FormatException {
        return null;
      }
      if (!_validInviteOrigin(origin)) return null;
      relay = RelayInvite(origin: origin, code: hexString(take(base, 32)));
    }
    return PairOffer(
      relay: relay,
      device: take(1, 16),
      pc: PublicKeys(take(17, 32), take(49, 32)),
      secret: take(81, 32),
      nonce: take(113, 16),
      expires: _i64(take(129, 8)),
    );
  }
}

int _i64(List<int> b) => ByteData.sublistView(Uint8List.fromList(b)).getInt64(0, Endian.big);
Uint8List _i64be(int v) => Uint8List(8)..buffer.asByteData().setInt64(0, v, Endian.big);

/// The transcript both the MAC and the phone's signature cover.
Uint8List pairTranscript(PairOffer o, PublicKeys phone, List<int> name) => frame('pygg-sync pair v1', [
      [_version], o.device, o.pc.x25519, o.pc.ed25519, o.nonce, _i64be(o.expires), phone.x25519, phone.ed25519, name,
    ]);
Uint8List pairSealInfo(List<int> device, List<int> nonce) => frame('pygg-sync pair-seal v1', [device, nonce]);

/// A phone name the PC accepts: 1–64 characters, not blank, no control characters.
String? validPhoneName(String name) {
  final n = name.trim();
  if (n.isEmpty || n.runes.length > maxPhoneName || n.runes.any((r) => r < 0x20 || (r >= 0x7f && r < 0xa0))) return null;
  return n;
}

/// What the phone sends for an offer: `pair-req v1` framing of the nonce,
/// the sealed {name, x25519, ed25519}, the MAC and the signature.
/// [ephemeralSecret] is only for test vectors; normally a fresh key is used.
Future<Uint8List> pairRequest(PairOffer offer, E2eeKeys phone, String name, {List<int>? ephemeralSecret}) async {
  final n = validPhoneName(name);
  if (n == null) throw const E2eeError(E2eeErrorKind.input);
  final nameBytes = utf8.encode(n);
  final p = await phone.public();
  final inner = frame('pygg-sync pair-inner v1', [nameBytes, p.x25519, p.ed25519]);
  final info = pairSealInfo(offer.device, offer.nonce);
  final Uint8List sealed;
  if (ephemeralSecret == null) {
    sealed = await Hpke.seal(offer.pc.x25519, info, const [], inner);
  } else {
    final (enc, ctx, _) = await Hpke.setupBaseSWith(offer.pc.x25519, info, ephemeralSecret);
    sealed = Uint8List.fromList([...enc, ...await ctx.seal(0, const [], inner)]);
  }
  final t = pairTranscript(offer, p, nameBytes);
  final mac = await pairMac(offer.secret, t);
  final sig = await phone.sign(frame('pygg-sync pair-sig v1', [t]));
  return frame('pygg-sync pair-req v1', [offer.nonce, sealed, mac, sig]);
}

String uuidString(List<int> b) {
  final h = hexString(b);
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

Uint8List? uuidBytes(String id) {
  final h = id.toLowerCase().replaceAll('-', '');
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(h) || id.length != 36) return null;
  return hexBytes(h);
}

String b64(List<int> data) => base64Url.encode(data).replaceAll('=', '');
Uint8List unb64(String text) {
  if (!RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(text)) throw const FormatException('not base64url');
  return Uint8List.fromList(base64Url.decode(base64Url.normalize(text)));
}
