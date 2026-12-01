import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../shared/components.dart';
import '../data/host_store.dart';
import '../domain/endpoint.dart';
import '../domain/host.dart';
import '../terminal/connect.dart';

/// Add or edit a saved host. [hostId] null = new host.
class HostEditPage extends ConsumerStatefulWidget {
  const HostEditPage({super.key, this.hostId});
  final String? hostId;
  @override
  ConsumerState<HostEditPage> createState() => _HostEditPageState();
}

class _HostEditPageState extends ConsumerState<HostEditPage> {
  final form = GlobalKey<FormState>();
  final label = TextEditingController();
  final address = TextEditingController();
  final port = TextEditingController(text: '22');
  final user = TextEditingController();
  final password = TextEditingController();
  HostAuth auth = HostAuth.password;
  String? keyId;
  bool savePassword = false;
  SshHost? original;
  bool loading = true;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final id = widget.hostId;
    if (id != null) {
      final h = (await ref.read(hostStoreProvider).all()).where((h) => h.id == id).firstOrNull;
      if (h != null) {
        original = h;
        label.text = h.label;
        address.text = h.address;
        port.text = '${h.port}';
        user.text = h.username;
        auth = h.auth;
        keyId = h.keyId;
        savePassword = h.passwordSaved;
      }
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  void dispose() {
    for (final c in [label, address, port, user, password]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<SshHost?> _save() async {
    if (!form.currentState!.validate()) return null;
    setState(() => busy = true);
    try {
      final store = ref.read(hostStoreProvider);
      final vault = ref.read(credentialVaultProvider);
      final id = original?.id ?? newSshId();
      final keepPw = auth == HostAuth.password && savePassword;
      final h = SshHost(
        id: id,
        label: label.text.trim(),
        address: address.text.trim(),
        port: int.parse(port.text.trim()),
        username: user.text.trim(),
        auth: auth,
        keyId: auth == HostAuth.key ? keyId : null,
        passwordSaved: keepPw && (password.text.isNotEmpty || (original?.passwordSaved ?? false)),
        createdAt: original?.createdAt ?? DateTime.now(),
        lastConnectedAt: original?.lastConnectedAt,
        // Keep the PC link. If the address changed, its verification no
        // longer matches this host's key and the host page shows it as
        // needing renewal (linkStatus), rather than silently dropping it.
        link: original?.link,
        logs: original?.logs ?? const [],
      );
      // Host first: if the password write then fails, connecting just asks
      // for it; a password is never stored for a host that was not saved.
      await store.save(h);
      if (keepPw && password.text.isNotEmpty) await vault.setPassword(id, password.text);
      if (!h.passwordSaved) await vault.clearPassword(id);
      password.clear();
      ref.read(sshDataVersionProvider.notifier).state++;
      return h;
    } on SshStoreDamaged catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e Nothing was saved.')));
      return null;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _delete() async {
    final h = original;
    if (h == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${h.title}?'),
        content: const Text('Removes the host and its saved password from this phone. Keys in the keychain and trusted host keys stay. Nothing changes on the server.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(credentialVaultProvider).clearPassword(h.id);
    await ref.read(hostStoreProvider).remove(h.id);
    ref.read(sshDataVersionProvider.notifier).state++;
    // The host's own page is gone too: back to the SSH screen.
    if (mounted) context.go('/ssh');
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final keys = ref.watch(sshKeysProvider).valueOrNull ?? const <SshKeyInfo>[];
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    return PageFrame(
      title: original == null ? 'Add host' : 'Edit host',
      subtitle: '',
      actions: [if (original != null) IconButton(tooltip: 'Delete host', onPressed: _delete, icon: const Icon(Icons.delete_outline_rounded))],
      children: [
        Panel(
          child: Form(
            key: form,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextFormField(controller: label, decoration: const InputDecoration(labelText: 'Name (optional)', hintText: 'Production VPS', counterText: ''), maxLength: 80),
              const SizedBox(height: Gap.md),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  flex: 3,
                  child: TextFormField(
                    controller: address,
                    decoration: const InputDecoration(labelText: 'Host', hintText: 'server.example.com or 192.168.1.10'),
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    validator: (v) {
                      try {
                        HostEndpoint.parse(v ?? '', 22);
                        return null;
                      } on EndpointError catch (e) {
                        return e.message;
                      }
                    },
                  ),
                ),
                const SizedBox(width: Gap.md),
                Expanded(
                  child: TextFormField(
                    controller: port,
                    decoration: const InputDecoration(labelText: 'Port'),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    validator: (v) {
                      final p = int.tryParse(v ?? '');
                      return p == null || p < 1 || p > 65535 ? '1–65535' : null;
                    },
                  ),
                ),
              ]),
              const SizedBox(height: Gap.md),
              TextFormField(
                controller: user,
                decoration: const InputDecoration(labelText: 'Username'),
                autocorrect: false,
                validator: (v) => SshHost.validUsername((v ?? '').trim()) ? null : 'Enter a username',
              ),
              const SizedBox(height: Gap.lg),
              SegmentedButton<HostAuth>(
                segments: const [
                  ButtonSegment(value: HostAuth.password, label: Text('Password'), icon: Icon(Icons.password_rounded)),
                  ButtonSegment(value: HostAuth.key, label: Text('Key'), icon: Icon(Icons.key_rounded)),
                ],
                selected: {auth},
                onSelectionChanged: (s) => setState(() => auth = s.first),
              ),
              const SizedBox(height: Gap.md),
              if (auth == HostAuth.password) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Save password on this phone'),
                  subtitle: Text(savePassword ? 'Kept in the phone\'s secure storage, never synced.' : 'Asked every time you connect.'),
                  value: savePassword,
                  onChanged: (v) => setState(() => savePassword = v),
                ),
                if (savePassword)
                  TextFormField(
                    controller: password,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(labelText: 'Password', helperText: original?.passwordSaved == true ? 'Leave empty to keep the saved one' : null),
                    validator: (v) => savePassword && (v ?? '').isEmpty && original?.passwordSaved != true ? 'Enter the password to save' : null,
                  ),
              ] else ...[
                if (keys.isEmpty)
                  Panel(
                    color: c.surfaceContainerHigh,
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('No keys yet.', style: t.bodyMedium),
                      TextButton.icon(onPressed: () => context.push('/ssh/keys'), icon: const Icon(Icons.add_rounded), label: const Text('Add a key to the keychain')),
                    ]),
                  )
                else
                  DropdownButtonFormField<String>(
                    initialValue: keys.any((k) => k.id == keyId) ? keyId : null,
                    decoration: const InputDecoration(labelText: 'Key'),
                    items: [for (final k in keys) DropdownMenuItem(value: k.id, child: Text('${k.label} · ${k.type}'))],
                    onChanged: (v) => setState(() => keyId = v),
                    validator: (v) => v == null ? 'Pick a key' : null,
                  ),
              ],
            ]),
          ),
        ),
        const SizedBox(height: Gap.md),
        FilledButton.icon(
          onPressed: busy
              ? null
              : () async {
                  final h = await _save();
                  if (h != null && context.mounted) {
                    final nav = Navigator.of(context, rootNavigator: true);
                    context.pop();
                    await connectHost(nav.context, h);
                  }
                },
          icon: const Icon(Icons.terminal_rounded),
          label: const Text('Save and connect'),
        ),
        const SizedBox(height: Gap.sm),
        OutlinedButton(
          onPressed: busy
              ? null
              : () async {
                  if (await _save() != null && context.mounted) context.pop();
                },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
