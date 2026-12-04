/// Signed, encrypted commands to a PC this phone paired with face to face
/// (docs/51 §4 "Phone → PC", step 3), mirroring `native/agent/src/signed.rs`.
///
/// Envelope (POST /v1/commands): `{deviceId, commandId, type, createdAt,
/// expires, viewer, ct, sig}`.
/// - `viewer`: this phone's Ed25519 key, 64 lowercase hex.
/// - `ct`: base64url HPKE seal to the PC's pinned X25519 key with
///   info = frame("pygg-sync cmd v1", [deviceId16, commandId16, viewer32]),
///   empty aad, over the inner JSON.
/// - `sig`: Ed25519 over frame("pygg-sync cmd-sig v1", [deviceId16,
///   commandId16, type, createdAt i64be, expires i64be, viewer32, SHA-256(ct)]).
library;

import 'dart:convert';
import 'dart:typed_data';
import '../models.dart';
import 'e2ee.dart';
import 'pairing.dart';

const commandTypes = {'start', 'prompt', 'stop', 'enqueue', 'cancel', 'move', 'pause', 'resume', 'diff', 'transcript', 'continue', 'decide', 'away', 'desk.open', 'desk.close'};

/// How long a signed command is valid (the PC refuses more than 150 s).
const commandLifetimeMs = 120000;

Uint8List _i64be(int v) => Uint8List(8)..buffer.asByteData().setInt64(0, v, Endian.big);

Uint8List commandSealInfo(List<int> device, List<int> command, List<int> viewer) => frame('pygg-sync cmd v1', [device, command, viewer]);

Future<Uint8List> commandSigMessage(List<int> device, List<int> command, String type, int createdAt, int expires, List<int> viewer, List<int> ct) async =>
    frame('pygg-sync cmd-sig v1', [device, command, utf8.encode(type), _i64be(createdAt), _i64be(expires), viewer, await sha256(ct)]);

/// JSON with object keys in sorted order at every level, as `serde_json`
/// writes a `Value`: the same command gives the same bytes in Rust and Dart.
String canonicalJson(Object? v) => jsonEncode(_sorted(v));
Object? _sorted(Object? v) {
  if (v is Map) {
    final keys = v.keys.map((k) => k as String).toList()..sort();
    return {for (final k in keys) k: _sorted(v[k])};
  }
  if (v is List) return [for (final x in v) _sorted(x)];
  return v;
}

/// Hex SHA-256 over exactly the approval the phone showed: approvalId,
/// sessionKey, tool, summary and each question with its options.
Future<String> approvalDigest(Approval a) => approvalDigestOf(
      approvalId: a.approvalId,
      sessionKey: a.sessionKey,
      tool: a.tool,
      summary: a.summary,
      questions: [
        for (final q in a.questions ?? const <ApprovalQuestion>[])
          (question: q.question, header: q.header, multiSelect: q.multiSelect, options: [for (final o in q.options) (label: o.label, description: o.description)]),
      ],
    );

typedef DigestQuestion = ({String question, String header, bool multiSelect, List<({String label, String description})> options});

Future<String> approvalDigestOf({required String approvalId, required String sessionKey, required String tool, required String summary, List<DigestQuestion> questions = const []}) async {
  final fields = <List<int>>[utf8.encode(approvalId), utf8.encode(sessionKey), utf8.encode(tool), utf8.encode(summary)];
  for (final q in questions) {
    fields.add(frame('pygg-sync question v1', [
      utf8.encode(q.question),
      utf8.encode(q.header),
      utf8.encode(q.multiSelect ? '1' : '0'),
      for (final o in q.options) frame('pygg-sync option v1', [utf8.encode(o.label), utf8.encode(o.description)]),
    ]));
  }
  return hexString(await sha256(frame('pygg-sync approval v1', fields)));
}

class SealedCommand {
  const SealedCommand({required this.envelope, required this.inner, required this.sigMessage});
  /// What goes to POST /v1/commands.
  final Map<String, Object> envelope;
  /// The inner JSON bytes that were sealed.
  final Uint8List inner;
  final Uint8List sigMessage;
}

/// Seals and signs one command. `fields` are the type's own inner fields
/// (for example workspaceId and prompt, or approvalId/behavior/answers/
/// approvalDigest for `decide`, or `on` for `away`).
/// [innerJson] and [ephemeralSecret] are only for test vectors.
Future<SealedCommand> sealCommand({
  required String deviceId,
  required List<int> pcX25519,
  required E2eeKeys phone,
  required String commandId,
  required String type,
  required int createdAt,
  int? expires,
  Map<String, Object?> fields = const {},
  Uint8List? innerJson,
  List<int>? ephemeralSecret,
}) async {
  final exp = expires ?? createdAt + commandLifetimeMs;
  final d = uuidBytes(deviceId), c = uuidBytes(commandId);
  if (d == null || c == null || !commandTypes.contains(type) || pcX25519.length != 32) throw const E2eeError(E2eeErrorKind.input);
  final viewer = (await phone.public()).ed25519;
  final pt = innerJson ??
      Uint8List.fromList(utf8.encode(canonicalJson({...fields, 'commandId': commandId, 'type': type, 'createdAt': createdAt, 'expires': exp})));
  final info = commandSealInfo(d, c, viewer);
  final Uint8List ct;
  if (ephemeralSecret == null) {
    ct = await Hpke.seal(pcX25519, info, const [], pt);
  } else {
    final (enc, ctx, _) = await Hpke.setupBaseSWith(pcX25519, info, ephemeralSecret);
    ct = Uint8List.fromList([...enc, ...await ctx.seal(0, const [], pt)]);
  }
  final msg = await commandSigMessage(d, c, type, createdAt, exp, viewer, ct);
  final sig = await phone.sign(msg);
  return SealedCommand(
    envelope: {
      'deviceId': deviceId, 'commandId': commandId, 'type': type, 'createdAt': createdAt, 'expires': exp,
      'viewer': hexString(viewer), 'ct': b64(ct), 'sig': b64(sig),
    },
    inner: pt,
    sigMessage: msg,
  );
}

/// Commands that act for the user (run code, approve, or turn Away off)
/// need the user's presence before signing (docs/51 §3 "Stolen unlocked phone").
bool needsPresence(String type, Map<String, Object?> fields) => switch (type) {
      'start' || 'prompt' || 'enqueue' || 'continue' => true,
      'decide' => fields['behavior'] == 'allow',
      'away' => fields['on'] == false,
      // Seeing the PC's screen is at least as sensitive as running a command there.
      'desk.open' => true,
      _ => false,
    };
