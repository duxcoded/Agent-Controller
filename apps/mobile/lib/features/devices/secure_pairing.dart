import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../core/approvals.dart';
import '../../core/e2ee/command_signer.dart' show pcTrustsPhone, phoneShortIdProvider;
import '../../core/e2ee/e2ee.dart';
import '../../core/e2ee/key_store.dart';
import '../../core/e2ee/pairing.dart';
import '../../core/e2ee/pinned_pcs.dart';
import '../../core/connection.dart';
import '../../core/models.dart';
import '../../core/session.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../settings/pairing_scanner.dart' show QrCamera;
import '../../shared/camera_permission.dart';

final e2eeKeyStoreProvider = Provider<E2eeKeyStore>((_) => const E2eeKeyStore());

/// This phone's fingerprint (keys are created the first time it is needed).
final phoneFingerprintProvider = FutureProvider<String>((ref) async {
  final keys = await ref.watch(e2eeKeyStoreProvider).loadOrCreate();
  return fingerprint(await keys.public());
});

/// The PC page's "Secure pairing" panel: whether this phone holds the PC's
/// keys, both fingerprints, and the way to (re)pair or forget.
class SecurePairingPanel extends ConsumerWidget {
  const SecurePairingPanel({super.key, required this.deviceId, required this.deviceName});
  final String deviceId, deviceName;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final pins = ref.watch(pinnedPcsProvider);
    final pinned = pins.valueOrNull?[deviceId];
    Device? device;
    for (final d in ref.watch(devicesProvider).valueOrNull ?? const <Device>[]) {
      if (d.id == deviceId) device = d;
    }
    // The PC's own list wins: a phone it removed is not paired, even if pinned.
    final removed = pinned != null && device != null && (device.privacy == 'not_trusted' || !pcTrustsPhone(device, ref.watch(phoneShortIdProvider).valueOrNull));
    final unverified = pinned != null && device?.privacy == 'unverified';
    final pin = removed ? null : pinned;
    Future<void> scan() => startFaceToFace(context, deviceId, deviceName);
    return Panel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(removed ? 'No longer trusted' : pin == null ? 'Not paired yet' : 'Paired face to face', style: t.titleMedium)),
        StatusPill(removed ? 'Removed on PC' : pin == null ? 'Not set up' : 'Pinned', active: pin != null, color: pin == null ? (removed ? c.tertiary : c.onSurfaceVariant) : null),
      ]),
      const SizedBox(height: Gap.sm),
      if (unverified)
        Padding(padding: const EdgeInsets.only(bottom: Gap.sm), child: Text("Can't verify this PC. What the relay passed on is not signed by $deviceName's pinned key, so nothing from it is shown. If Pygg Sync was reinstalled on the PC, pair again.",
            style: t.bodyMedium?.copyWith(color: c.error))),
      if (removed)
        Text('This PC no longer trusts this phone, so it ignores approvals and commands from it. In Pygg Sync on $deviceName, open Phone and click Add a phone, then scan the QR here.',
            style: t.bodyMedium?.copyWith(color: c.onSurfaceVariant))
      else if (pin == null)
        Text('In Pygg Sync on $deviceName, open Phone and click Add a phone, then scan the QR here. This phone keeps the PC\'s keys, so later it can check what the PC sends and sign what you ask it to do.',
            style: t.bodyMedium?.copyWith(color: c.onSurfaceVariant))
      else ...[
        FutureBuilder<String>(future: fingerprint(pin.keys), builder: (_, s) => FactRow(label: 'This PC', value: s.data, monospace: true)),
        FactRow(label: 'This phone', value: ref.watch(phoneFingerprintProvider).valueOrNull, monospace: true),
        FactRow(label: 'Pinned', value: clockTime(pin.pinnedAt), last: true),
        const SizedBox(height: Gap.sm),
        Text('Both fingerprints should match what Pygg Sync shows on the PC.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
      ],
      const SizedBox(height: Gap.md),
      Row(children: [
        Expanded(child: FilledButton.icon(onPressed: scan, icon: const Icon(Icons.qr_code_scanner_rounded), label: Text(pin == null ? 'Pair face to face' : 'Pair again'))),
        if (pin != null) ...[
          const SizedBox(width: Gap.sm),
          Expanded(child: OutlinedButton(onPressed: () async {
            final ok = await showDialog<bool>(context: context, builder: (d) => AlertDialog(
              title: const Text('Forget this PC\'s keys?'),
              content: Text('This phone stops trusting $deviceName\'s keys. To pair again, scan a new QR on the PC. Also remove this phone in Pygg Sync on the PC.'),
              actions: [TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')), FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Forget'))],
            ));
            if (ok == true) {
              await ref.read(pinnedPcStoreProvider).forget(deviceId);
              ref.invalidate(pinnedPcsProvider);
            }
          }, child: const Text('Forget'))),
        ],
      ]),
    ]));
  }
}

/// Opens the camera for a PC's face-to-face QR (after the camera rationale).
Future<void> startFaceToFace(BuildContext context, String deviceId, String deviceName) async {
  if (!await ensureCameraPermission(context, purpose: 'To pair face to face, this phone reads the QR that Pygg Sync shows on $deviceName.')) return;
  if (!context.mounted) return;
  await Navigator.of(context, rootNavigator: true)
      .push(MaterialPageRoute<void>(builder: (_) => SecurePairPage(deviceId: deviceId, deviceName: deviceName)));
}

/// Same relay? Compares origins the way the relay URL is saved.
bool sameRelay(String a, String b) {
  final x = Uri.tryParse(a.trim()), y = Uri.tryParse(b.trim());
  return x != null && y != null && x.origin == y.origin;
}

/// A face-to-face QR read by another scanner (Settings, Home): continue with
/// that PC. A v2 QR ("Add a phone" on the PC) also connects this phone to the
/// PC's relay first, after the user reviewed the relay address.
Future<void> openScannedFaceToFace(BuildContext context, WidgetRef ref, PairOffer offer) async {
  // Connecting from a v2 QR replaces Home's "Pair this phone" card (the
  // caller) with the dashboard, which disposes the caller's context and ref.
  // Everything after the first await uses the root navigator and the app's
  // provider container instead, so the review still opens.
  final nav = Navigator.of(context, rootNavigator: true);
  final app = ProviderScope.containerOf(context, listen: false);
  Future<void> explain(String title, String message) async {
    if (!nav.mounted) return;
    await showDialog<void>(context: nav.context, builder: (d) => AlertDialog(
          icon: const Icon(Icons.qr_code_2_rounded),
          title: Text(title),
          content: Text(message),
          actions: [FilledButton(onPressed: () => Navigator.pop(d), child: const Text('OK'))],
        ));
  }
  final invite = offer.relay, current = app.read(configProvider);
  if (current == null && invite == null) {
    return explain('This QR has no relay code',
        "The PC could not get a one-time code from its relay, so this QR cannot connect a new phone. In Pygg Sync on the PC, open Phone and click Add a phone again. If the QR still has no code, check the PC's connection to its relay, or enter a relay code in Settings first.");
  }
  if (offer.expired()) return explain('This code has expired', 'Show a new QR on the PC and scan it again.');
  var justConnected = false;
  if (invite != null && (current == null || !sameRelay(current.url, invite.origin))) {
    final ok = await showDialog<bool>(context: nav.context, builder: (d) => AlertDialog(
          icon: const Icon(Icons.dns_outlined),
          title: Text(current == null ? 'Connect to this relay?' : 'Switch to another relay?'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(current == null
                ? "This QR connects this phone to your PC's relay, then pairs it with that PC. Check that this is your relay:"
                : "This QR is for a different relay than the one this phone uses now (${Uri.parse(current.url).host}). Switching disconnects this phone from that relay. The PC's relay:"),
            const SizedBox(height: Gap.md),
            SelectableText(invite.origin, style: mono(Theme.of(d).textTheme.titleSmall)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: Text(current == null ? 'Connect' : 'Switch')),
          ],
        ));
    if (ok != true || !nav.mounted) return;
    final RelayConfig next;
    try {
      next = await app.read(viewerClaimProvider)(invite.origin, invite.code);
    } on PairingException catch (e) {
      await explain('Could not connect', e.message);
      return;
    }
    await app.read(sessionProvider).adopt(next);
    app.invalidate(devicesProvider);
    justConnected = true;
  }
  // Look for the PC in this phone's list, for its name. A fresh connection
  // loads its list first, so give it a few seconds. A PC that already trusts
  // other phones is hidden from new ones until it trusts them too, so a PC
  // missing from the list is still paired with: the QR carries its key, the
  // fingerprints are compared on both screens, and the relay's mailbox answers
  // 404 (shown on the review page) when the PC really is not on this relay.
  Device? pc;
  final until = DateTime.now().add(justConnected ? const Duration(seconds: 5) : Duration.zero);
  for (var first = true;; first = false) {
    if (!first) {
      await Future<void>.delayed(const Duration(milliseconds: 800));
      app.invalidate(devicesProvider);
    }
    List<Device> devices;
    try {
      devices = await app.read(devicesProvider.future).timeout(const Duration(seconds: 10));
    } catch (_) {
      devices = app.read(devicesProvider).valueOrNull ?? const <Device>[];
    }
    for (final d in devices) {
      if (d.id == offer.deviceId) pc = d;
    }
    if (pc != null || DateTime.now().isAfter(until) || app.read(configProvider) == null) break;
  }
  if (app.read(configProvider) == null) return;
  final name = pc?.name ?? 'your PC';
  if (offer.expired()) return explain('This code has expired', 'Show a new QR on $name and scan it again.');
  if (!nav.mounted) return;
  await nav.push(MaterialPageRoute<void>(builder: (_) => SecurePairPage(deviceId: offer.deviceId, deviceName: name, initialOffer: offer)));
}

/// On Home: PCs that now only take signed commands while this phone has not
/// paired with them, so approving and running work from here stopped.
class FaceToFacePrompts extends ConsumerWidget {
  const FaceToFacePrompts({super.key, required this.devices});
  final List<Device> devices;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pins = ref.watch(pinnedPcsProvider).valueOrNull;
    if (pins == null) return const SizedBox.shrink();
    final me = ref.watch(phoneShortIdProvider).valueOrNull;
    // Not pinned, pinned but not (or no longer) trusted by the PC, or its
    // data could not be verified: each gets one clear way forward.
    bool notTrusted(Device d) => pins.containsKey(d.id) && (d.privacy == 'not_trusted' || !pcTrustsPhone(d, me));
    bool unverified(Device d) => pins.containsKey(d.id) && d.privacy == 'unverified';
    // A request sent in the last 10 minutes that the PC has not accepted yet.
    bool justSent(Device d) => notTrusted(d) && DateTime.now().difference(pins[d.id]!.pinnedAt) < const Duration(minutes: 10);
    final waiting = [for (final d in devices) if (d.signed && (!pins.containsKey(d.id) || notTrusted(d) || unverified(d))) d];
    final c = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Column(children: [
      for (final d in waiting)
        Panel(accent: unverified(d) ? c.error : c.tertiary, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(unverified(d) ? "Can't verify ${d.name}" : justSent(d) ? 'Waiting for ${d.name}' : 'Pair with ${d.name} face to face', style: t.titleMedium),
          const SizedBox(height: Gap.xs),
          Text(unverified(d)
              ? "What the relay passed on is not signed by ${d.name}'s key, so nothing from it is shown. If Pygg Sync was reinstalled on the PC or this phone was added again, scan the QR again: in Pygg Sync on the PC, open Phone and click Add a phone."
              : justSent(d)
                  ? 'This phone asked ${d.name} to trust it. On the PC, click "It matches, add" if it shows the number this phone showed. If the request expired, scan a new QR.'
                  : notTrusted(d)
                      ? 'This PC does not trust this phone, so it ignores approvals and commands from it. In Pygg Sync on the PC, open Phone and click Add a phone, then scan the QR here.'
                      : '${d.name} only accepts approvals and commands from phones it trusts. In Pygg Sync on the PC, open Phone and click Add a phone, then scan the QR here.',
              style: t.bodyMedium?.copyWith(color: c.onSurfaceVariant)),
          const SizedBox(height: Gap.md),
          FilledButton.icon(onPressed: () => startFaceToFace(context, d.id, d.name), icon: const Icon(Icons.qr_code_scanner_rounded),
              label: Text(justSent(d) ? 'Scan a new QR' : 'Scan the QR')),
        ])),
    ]);
  }
}

/// Scan → review fingerprints and name → send → "click Add on the PC".
class SecurePairPage extends ConsumerStatefulWidget {
  const SecurePairPage({super.key, required this.deviceId, required this.deviceName, this.initialOffer, this.now});
  final String deviceId, deviceName;
  /// Tests start from a scanned offer and a fixed clock.
  final PairOffer? initialOffer;
  final DateTime Function()? now;
  @override
  ConsumerState<SecurePairPage> createState() => _SecurePairPageState();
}

enum _Step { scan, review, sending, sent }

class _SecurePairPageState extends ConsumerState<SecurePairPage> {
  late _Step step = widget.initialOffer == null ? _Step.scan : _Step.review;
  late PairOffer? offer = widget.initialOffer;
  final name = TextEditingController(text: 'Android phone');
  final controller = MobileScannerController(formats: [BarcodeFormat.qrCode]);
  /// While waiting for the PC: ask the relay often, so the page notices as
  /// soon as the PC's heartbeat is sealed for this phone (the PC trusts it).
  Timer? _watch, _close;
  String? scanError, sendError, pcPrint, phonePrint;
  PinCheck? pinCheck;
  bool acceptChange = false;
  DateTime now() => (widget.now ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    name.addListener(() => setState(() {}));
    if (offer != null) _review(offer!);
    // Suggest the phone's own model name, unless the user already typed one.
    phoneModelName().then((n) {
      if (mounted && n != null && name.text == 'Android phone') name.text = n;
    });
  }

  @override
  void dispose() {
    _watch?.cancel();
    _close?.cancel();
    offer?.secret.fillRange(0, offer!.secret.length, 0);
    controller.dispose();
    name.dispose();
    super.dispose();
  }

  Future<void> _review(PairOffer o) async {
    final keys = await ref.read(e2eeKeyStoreProvider).loadOrCreate();
    final check = await ref.read(pinnedPcStoreProvider).check(o.deviceId, o.pc);
    final pc = await fingerprint(o.pc), me = await fingerprint(await keys.public());
    if (!mounted) return;
    setState(() {
      offer = o;
      pinCheck = check;
      pcPrint = pc;
      phonePrint = me;
      step = _Step.review;
    });
  }

  void _detected(BarcodeCapture capture) {
    if (step != _Step.scan) return;
    for (final b in capture.barcodes) {
      final o = PairOffer.scan(b.rawValue);
      if (o == null) continue;
      HapticFeedback.mediumImpact();
      if (o.deviceId != widget.deviceId) {
        setState(() => scanError = 'This QR belongs to another PC. Open Pygg Sync on ${widget.deviceName} and scan its QR.');
        return;
      }
      if (o.expired(now: now())) {
        setState(() => scanError = 'This QR has expired. Show a new one on the PC.');
        return;
      }
      setState(() {
        step = _Step.review;
        scanError = null;
      });
      _review(o);
      return;
    }
    setState(() => scanError ??= 'This is not a Pygg Sync secure pairing QR.');
  }

  Future<void> _send() async {
    final o = offer!, config = ref.read(configProvider);
    if (config == null) return setState(() => sendError = 'Connect this phone to your relay first.');
    if (o.expired(now: now())) return setState(() => sendError = 'This QR has expired. Show a new one on the PC and scan again.');
    setState(() {
      step = _Step.sending;
      sendError = null;
    });
    try {
      final keys = await ref.read(e2eeKeyStoreProvider).loadOrCreate();
      final request = await pairRequest(o, keys, name.text);
      await ref.read(remoteApiProvider).pair(config, deviceId: o.deviceId, request: b64(request));
      await ref.read(pinnedPcStoreProvider).pin(o.deviceId, o.pc, now: now(), relay: config.url);
      // The QR secret is used once: wipe it from memory as soon as it was sent.
      o.secret.fillRange(0, o.secret.length, 0);
      ref.invalidate(pinnedPcsProvider);
      HapticFeedback.mediumImpact();
      if (mounted) setState(() => step = _Step.sent);
      _watch = Timer.periodic(const Duration(seconds: 2), (_) => ref.invalidate(devicesProvider));
    } on PcNotOnRelay catch (e) {
      // Same relay, other login (another account, or a login from before the
      // PC moved into one): the QR's unused relay code signs this phone in to
      // the PC's login, then the request goes again.
      final invite = o.relay;
      if (invite != null && !_switched && sameRelay(config.url, invite.origin) && mounted && await _askSwitch()) {
        try {
          final next = await ref.read(viewerClaimProvider)(invite.origin, invite.code);
          await ref.read(sessionProvider).adopt(next);
          ref.invalidate(devicesProvider);
          _switched = true;
          return await _send();
        } on PairingException catch (p) {
          if (mounted) setState(() {
            step = _Step.review;
            sendError = p.message;
          });
          return;
        }
      }
      if (mounted) setState(() {
        step = _Step.review;
        sendError = e.message;
      });
    } on ApprovalFailure catch (e) {
      if (mounted) setState(() {
        step = _Step.review;
        sendError = e.message;
      });
    } on E2eeError {
      if (mounted) setState(() {
        step = _Step.review;
        sendError = 'This QR could not be used. Show a new one on the PC and scan again.';
      });
    }
  }

  bool _switched = false;

  Future<bool> _askSwitch() async => await showDialog<bool>(context: context, builder: (d) => AlertDialog(
            icon: const Icon(Icons.swap_horiz_rounded),
            title: const Text("Use the PC's login?"),
            content: const Text("This PC is on your relay, but under another login than this phone's (for example another Pygg Sync account). This QR can sign this phone in to the PC's login. PCs that only the current login sees will no longer show on this phone."),
            actions: [
              TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Switch and send')),
            ],
          )) ==
      true;

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    Device? device;
    for (final d in ref.watch(devicesProvider).valueOrNull ?? const <Device>[]) {
      if (d.id == widget.deviceId) device = d;
    }
    final trusted = step == _Step.sent && device?.privacy == 'verified';
    final pcName = device?.name ?? widget.deviceName;
    if (trusted && _watch != null) {
      _watch?.cancel();
      _watch = null;
      HapticFeedback.mediumImpact();
      _close = Timer(const Duration(seconds: 3), () { if (mounted) Navigator.of(context).maybePop(); });
    }
    if (step == _Step.scan) {
      return Scaffold(
        appBar: AppBar(title: const Text('Pair face to face')),
        body: SafeArea(child: Column(children: [
          Padding(padding: const EdgeInsets.all(Gap.lg), child: Text('In Pygg Sync on ${widget.deviceName}, open Phone and click Add a phone. Point the camera at the QR it shows.',
              style: t.bodyMedium)),
          Expanded(child: QrCamera(controller: controller, onDetect: _detected)),
          Padding(padding: const EdgeInsets.all(Gap.lg), child: Text(scanError ?? 'Scan it on the PC screen in front of you. The QR works once and expires after five minutes.',
              style: t.bodyMedium?.copyWith(color: scanError == null ? c.onSurfaceVariant : c.error))),
        ])),
      );
    }
    final o = offer;
    final validName = validPhoneName(name.text) != null;
    final changed = pinCheck == PinCheck.changed;
    return Scaffold(
      appBar: AppBar(title: Text(step == _Step.sent ? (trusted ? 'Paired' : 'Waiting for the PC') : 'Pair face to face')),
      body: SafeArea(child: ListView(padding: const EdgeInsets.all(Gap.lg), children: [
        if (o == null || pcPrint == null) const Center(child: Padding(padding: EdgeInsets.all(Gap.xl), child: CircularProgressIndicator()))
        else if (step == _Step.sent && trusted) ...[
          const Center(child: SyncMascot(MascotPose.success, size: 120)),
          const SizedBox(height: Gap.md),
          Text('Paired with $pcName', style: t.headlineSmall),
          const SizedBox(height: Gap.sm),
          Text('$pcName trusts this phone now. What it sends is signed by its key, and approvals from here are signed by this phone.', style: t.bodyMedium),
          const SizedBox(height: Gap.xl),
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Done')),
        ] else if (step == _Step.sent) ...[
          const Center(child: SyncMascot(MascotPose.waiting, size: 120)),
          const SizedBox(height: Gap.md),
          Text('Check that your PC shows this number:', style: t.headlineSmall),
          const SizedBox(height: Gap.sm),
          _Print(label: 'This phone', value: phonePrint!),
          const SizedBox(height: Gap.md),
          Text('Pygg Sync on $pcName asks whether to add "${validPhoneName(name.text)}". If it shows the same number, click "It matches, add". If not, click Decline.',
              style: t.bodyMedium),
          const SizedBox(height: Gap.sm),
          _Print(label: 'This PC\'s fingerprint', value: pcPrint!),
          const SizedBox(height: Gap.xl),
          FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Done')),
        ] else ...[
          if (changed)
            Panel(accent: c.error, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('This PC\'s key changed', style: t.titleMedium?.copyWith(color: c.error)),
              const SizedBox(height: Gap.xs),
              Text('This phone paired with ${widget.deviceName} before, with a different key. That is expected only if Pygg Sync was reinstalled on it. Otherwise someone may be pretending to be your PC.',
                  style: t.bodyMedium),
              CheckboxListTile(contentPadding: EdgeInsets.zero, value: acceptChange, onChanged: (v) => setState(() => acceptChange = v == true),
                  title: const Text('I reinstalled Pygg Sync on this PC')),
            ])),
          Text('Compare with the PC', style: t.titleMedium),
          const SizedBox(height: Gap.xs),
          Text('The PC shows the same numbers. If they differ, stop here.', style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
          const SizedBox(height: Gap.md),
          _Print(label: 'This PC\'s fingerprint', value: pcPrint!),
          const SizedBox(height: Gap.sm),
          _Print(label: 'This phone', value: phonePrint!),
          const SizedBox(height: Gap.lg),
          TextField(controller: name, maxLength: maxPhoneName, enabled: step != _Step.sending,
              decoration: InputDecoration(labelText: 'Name shown on the PC', errorText: validName ? null : 'Enter a name without line breaks')),
          if (sendError != null) Padding(padding: const EdgeInsets.only(bottom: Gap.sm), child: Text(sendError!, style: t.bodyMedium?.copyWith(color: c.error))),
          FilledButton(
            onPressed: step == _Step.sending || !validName || (changed && !acceptChange) ? null : _send,
            child: step == _Step.sending ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('Send to the PC'),
          ),
          const SizedBox(height: Gap.sm),
          Text('Your relay only passes this on: it cannot read it, and it cannot swap in its own keys without the PC noticing.',
              style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
        ],
      ])),
    );
  }
}

class _Print extends StatelessWidget {
  const _Print({required this.label, required this.value});
  final String label, value;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    return Panel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: t.labelLarge?.copyWith(color: c.onSurfaceVariant)),
      const SizedBox(height: Gap.xs),
      Semantics(label: '$label fingerprint ${value.split('').join(' ')}', excludeSemantics: true,
          child: Text(value, style: mono(t.headlineSmall)?.copyWith(letterSpacing: 1))),
    ]));
  }
}
