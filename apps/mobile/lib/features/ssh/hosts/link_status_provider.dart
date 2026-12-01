import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/e2ee/e2ee.dart' as e2ee;
import '../../../core/e2ee/pinned_pcs.dart';
import '../../../core/models.dart';
import '../../../core/state.dart';
import '../data/known_hosts_store.dart';
import '../domain/host.dart';
import '../domain/host_link.dart';
import '../terminal/connect.dart';

final _knownHostKeyProvider = FutureProvider.family<String?, String>((ref, endpoint) async {
  ref.watch(sshDataVersionProvider);
  try {
    return (await ref.watch(knownHostsStoreProvider).lookup(endpoint))?.fingerprint;
  } on KnownHostsDamaged {
    return null;
  }
});

/// The link's meaning right now, the same everywhere it is shown (host
/// page, PC page): never the raw stored flag.
LinkStatus watchLinkStatus(WidgetRef ref, SshHost host) {
  final link = host.link;
  if (link == null) return LinkStatus.none;
  final config = ref.watch(configProvider);
  final devices = config == null ? const <Device>[] : (ref.watch(devicesProvider).valueOrNull ?? const <Device>[]);
  final pin = (ref.watch(pinnedPcsProvider).valueOrNull ?? const {})[link.deviceId];
  final hostKey = ref.watch(_knownHostKeyProvider(host.endpoint.canonical)).valueOrNull;
  return linkStatus(link: link, currentRelay: config?.url, devices: devices, pinnedEd25519: pin == null ? null : e2ee.hexString(pin.keys.ed25519), knownHostKey: hostKey);
}
