import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/connection.dart';
import '../../core/e2ee/pairing.dart';
import '../../core/pairing_qr.dart';
import '../../core/session.dart';
import '../../core/state.dart';
import '../../shared/camera_permission.dart';
import '../../shared/components.dart';
import '../devices/secure_pairing.dart' show openScannedFaceToFace;
import 'pairing_scanner.dart';

/// Home's "Scan the QR": the PC's Add a phone QR (connects and pairs in one
/// go) or a relay administrator's pairing QR (connects after the user checked
/// the relay address).
Future<void> scanAnyQr(BuildContext context, WidgetRef ref) async {
  if (!await ensureCameraPermission(context, purpose: 'To connect, this phone reads the QR that Pygg Sync shows on your PC (Phone › Add a phone).')) return;
  if (!context.mounted) return;
  final scanned = await Navigator.of(context, rootNavigator: true).push<Object>(MaterialPageRoute(builder: (_) => const PairingScannerPage()));
  if (!context.mounted || scanned == null) return;
  if (scanned is PairOffer) return openScannedFaceToFace(context, ref, scanned);
  // "Enter code manually instead": open the form in Settings rather than
  // dropping the user back where they started.
  if (scanned == manualEntry) {
    context.push('/settings');
    return;
  }
  if (scanned is! PairingQr) return;
  final ok = await showDialog<bool>(context: context, builder: (d) => AlertDialog(
        icon: const Icon(Icons.dns_outlined),
        title: const Text('Connect to this relay?'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(ref.read(configProvider) == null
              ? 'Check that this is your relay:'
              : 'This replaces the relay this phone uses now. Check that this is your relay:'),
          const SizedBox(height: Gap.md),
          SelectableText(scanned.origin, style: mono(Theme.of(d).textTheme.titleSmall)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Connect')),
        ],
      ));
  if (ok != true || !context.mounted) return;
  try {
    final next = await ref.read(viewerClaimProvider)(scanned.origin, scanned.code);
    await ref.read(sessionProvider).adopt(next);
    ref.invalidate(devicesProvider);
  } on PairingException catch (e) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
  }
}

/// Why this phone was signed out (the PC removed it, or the relay revoked
/// its login), until the user dismisses it. On Home ([scan]) it also carries
/// the way back in, so the action sits on the first screen above the bar.
class SignedOutNotice extends ConsumerWidget {
  const SignedOutNotice({super.key, this.scan = false});
  final bool scan;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notice = ref.watch(signedOutNoticeProvider);
    if (notice == null || ref.watch(configProvider) != null) return const SizedBox.shrink();
    final c = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Panel(accent: c.tertiary, child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(Icons.logout_rounded, color: c.tertiary),
      const SizedBox(width: Gap.md),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Signed out', style: t.titleMedium),
        const SizedBox(height: Gap.xs),
        Text(notice, style: t.bodyMedium?.copyWith(color: c.onSurfaceVariant)),
        if (scan) ...[
          const SizedBox(height: Gap.md),
          FilledButton.icon(onPressed: () => scanAnyQr(context, ref), icon: const Icon(Icons.qr_code_scanner), label: const Text('Scan the QR')),
          TextButton(onPressed: () => context.push('/settings'), child: const Text('Enter a relay code instead')),
        ],
      ])),
      IconButton(tooltip: 'Dismiss', onPressed: () => ref.read(sessionProvider).dismissNotice(), icon: const Icon(Icons.close_rounded)),
    ]));
  }
}
