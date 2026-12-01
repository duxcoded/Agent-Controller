import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../shared/components.dart';
import '../data/host_store.dart';
import '../domain/host.dart';
import '../terminal/connect.dart';
import 'error_panel.dart';

/// Private keys on this phone. Shows public facts only; the key text and any
/// passphrase stay in secure storage. Keys are imported, not generated, for
/// now (generation waits for a reviewed API).
class KeychainPage extends ConsumerWidget {
  const KeychainPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final keys = ref.watch(sshKeysProvider);
    final mono = const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 11.5);
    return PageFrame(
      title: 'Keychain',
      subtitle: 'Keys stay in this phone\'s secure storage and are never synced. Losing the phone means removing its public keys from your servers\' authorized_keys.',
      actions: [IconButton(tooltip: 'Add key', onPressed: () => _import(context, ref), icon: const Icon(Icons.add_rounded))],
      children: [
        switch (keys) {
          AsyncData(:final value) when value.isEmpty => EmptyPanel(
              icon: Icons.key_off_rounded,
              title: 'No keys',
              message: 'Paste an Ed25519 (recommended), ECDSA or RSA private key.',
              action: FilledButton.icon(onPressed: () => _import(context, ref), icon: const Icon(Icons.add_rounded), label: const Text('Add key')),
            ),
          AsyncData(:final value) => Column(children: [
              for (final k in value)
                Panel(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(child: Text(k.label, style: t.titleSmall)),
                      if (k.encrypted) Tooltip(message: k.passphraseSaved ? 'Passphrase saved' : 'Passphrase asked on connect', child: Icon(k.passphraseSaved ? Icons.lock_open_rounded : Icons.lock_rounded, size: 18, color: c.onSurfaceVariant)),
                    ]),
                    const SizedBox(height: Gap.xs),
                    SelectableText('${k.type}\n${k.fingerprint}', style: mono.copyWith(color: c.onSurfaceVariant)),
                    const SizedBox(height: Gap.sm),
                    Row(children: [
                      TextButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: k.publicKey));
                          if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Public key copied. Add it to ~/.ssh/authorized_keys on the server.')));
                        },
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        label: const Text('Copy public key'),
                      ),
                      const Spacer(),
                      IconButton(tooltip: 'Delete ${k.label}', onPressed: () => _delete(context, ref, k), icon: const Icon(Icons.delete_outline_rounded)),
                    ]),
                  ]),
                ),
            ]),
          AsyncError(:final error) => SshErrorPanel(
              error is SshStoreDamaged ? '$error Nothing was changed.' : 'Keys could not be read from this phone\'s secure storage.',
              onRetry: () => ref.invalidate(sshKeysProvider),
            ),
          _ => const SizedBox(height: 48),
        },
      ],
    );
  }

  Future<void> _delete(BuildContext context, WidgetRef ref, SshKeyInfo k) async {
    final hosts = await ref.read(hostStoreProvider).all();
    final users = hosts.where((h) => h.keyId == k.id).toList();
    if (!context.mounted) return;
    if (users.isNotEmpty) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Key in use'),
          content: Text('Used by ${users.map((h) => h.title).join(', ')}. Pick another key for ${users.length == 1 ? 'that host' : 'those hosts'} first.'),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
        ),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${k.label}"?'),
        content: const Text('The private key is removed from this phone and cannot be recovered here. Servers keep accepting it until you remove its public key from authorized_keys.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ref.read(credentialVaultProvider).deleteKey(k.id, hosts: hosts);
    } on KeyInUse {
      return;
    }
    ref.read(sshDataVersionProvider.notifier).state++;
  }

  Future<void> _import(BuildContext context, WidgetRef ref) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        builder: (_) => const _ImportKeySheet(),
      );
}

class _ImportKeySheet extends ConsumerStatefulWidget {
  const _ImportKeySheet();
  @override
  ConsumerState<_ImportKeySheet> createState() => _ImportKeySheetState();
}

class _ImportKeySheetState extends ConsumerState<_ImportKeySheet> {
  final label = TextEditingController();
  final pem = TextEditingController();
  final passphrase = TextEditingController();
  bool savePassphrase = false;
  String? error;
  bool busy = false;

  @override
  void dispose() {
    label.dispose();
    pem.dispose();
    passphrase.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (d?.text != null) setState(() => pem.text = d!.text!);
  }

  Future<void> _save() async {
    setState(() => (busy = true, error = null));
    try {
      await ref.read(credentialVaultProvider).importKey(label: label.text, pem: pem.text.trim(), passphrase: passphrase.text.isEmpty ? null : passphrase.text, savePassphrase: savePassphrase);
      ref.read(sshDataVersionProvider.notifier).state++;
      if (mounted) Navigator.pop(context);
    } on KeyImportError catch (e) {
      setState(() => error = e.message);
    } on SshStoreDamaged catch (e) {
      setState(() => error = '$e Nothing was saved.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(Gap.xl, 0, Gap.xl, Gap.xl + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Add key', style: t.titleLarge),
        const SizedBox(height: Gap.md),
        TextField(controller: label, decoration: const InputDecoration(labelText: 'Name', hintText: 'laptop-ed25519')),
        const SizedBox(height: Gap.md),
        TextField(
          controller: pem,
          minLines: 4,
          maxLines: 8,
          enableSuggestions: false,
          autocorrect: false,
          style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12),
          decoration: InputDecoration(
            labelText: 'Private key',
            hintText: '-----BEGIN OPENSSH PRIVATE KEY-----',
            alignLabelWithHint: true,
            suffixIcon: IconButton(tooltip: 'Paste', onPressed: _paste, icon: const Icon(Icons.content_paste_rounded)),
          ),
        ),
        const SizedBox(height: Gap.md),
        TextField(controller: passphrase, obscureText: true, enableSuggestions: false, autocorrect: false, decoration: const InputDecoration(labelText: 'Passphrase (if the key has one)')),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Save passphrase'),
          subtitle: Text(savePassphrase ? 'Kept in secure storage with the key.' : 'Asked every time the key is used.'),
          value: savePassphrase,
          onChanged: (v) => setState(() => savePassphrase = v),
        ),
        if (error != null) Padding(padding: const EdgeInsets.only(bottom: Gap.sm), child: Text(error!, style: t.bodyMedium?.copyWith(color: c.error))),
        FilledButton(onPressed: busy ? null : _save, child: const Text('Add key')),
      ]),
    );
  }
}
