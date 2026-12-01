import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../shared/components.dart';
import '../data/known_hosts_store.dart';
import '../domain/known_host.dart';
import '../terminal/connect.dart';
import 'error_panel.dart';

/// Server keys this phone trusts. Forgetting one is the only way to accept a
/// changed key, and it asks first.
class KnownHostsPage extends ConsumerStatefulWidget {
  const KnownHostsPage({super.key});
  @override
  ConsumerState<KnownHostsPage> createState() => _KnownHostsPageState();
}

class _KnownHostsPageState extends ConsumerState<KnownHostsPage> {
  Map<String, KnownHost>? known;
  bool damaged = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final k = await ref.read(knownHostsStoreProvider).all();
      if (mounted) setState(() => (known = k, damaged = false));
    } on KnownHostsDamaged {
      if (mounted) setState(() => (known = {}, damaged = true));
    }
  }

  Future<void> _forget(KnownHost h) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this host key?'),
        content: Text('The next connection to ${h.endpoint} will ask you to check a key again. Only do this if you confirmed on the server that its key really changed.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Forget')),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(knownHostsStoreProvider).forget(h.endpoint);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    const mono = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 11);
    return PageFrame(
      title: 'Known hosts',
      subtitle: 'Server keys you checked and trusted. A server showing a different key is blocked before anything is sent.',
      children: [
        if (damaged)
          // Never suggest deleting the keys as the fix: that would silently
          // re-trust whatever answers next.
          SshErrorPanel("Saved host keys could not be read. Connections are blocked. Try again, or restore the phone's secure storage.", onRetry: _load)
        else if (known == null)
          const SizedBox(height: 48)
        else if (known!.isEmpty)
          const EmptyPanel(icon: Icons.fingerprint_rounded, title: 'None yet', message: 'Keys you trust when connecting appear here.')
        else
          for (final h in known!.values)
            Panel(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.sm, Gap.sm, Gap.sm),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(h.endpoint, style: t.titleSmall),
                    Text('${h.keyType}  ${h.fingerprint}', style: mono.copyWith(color: c.onSurfaceVariant)),
                  ]),
                ),
                IconButton(tooltip: 'Forget key', onPressed: () => _forget(h), icon: const Icon(Icons.delete_outline_rounded)),
              ]),
            ),
      ],
    );
  }
}
