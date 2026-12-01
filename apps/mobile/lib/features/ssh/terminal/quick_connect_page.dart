import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../shared/components.dart';
import '../domain/endpoint.dart';
import '../domain/host.dart';
import '../engine/ssh_transport.dart';
import 'connect.dart';

/// One-off connection: nothing typed here is saved. Trusted host keys are
/// still pinned (Known hosts).
class QuickConnectPage extends StatefulWidget {
  const QuickConnectPage({super.key});
  @override
  State<QuickConnectPage> createState() => _QuickConnectPageState();
}

class _QuickConnectPageState extends State<QuickConnectPage> {
  final form = GlobalKey<FormState>();
  final host = TextEditingController();
  final port = TextEditingController(text: '22');
  final user = TextEditingController();
  final password = TextEditingController();
  final keyText = TextEditingController();
  final passphrase = TextEditingController();
  bool useKey = false;

  @override
  void dispose() {
    for (final c in [host, port, user, password, keyText, passphrase]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _connect() async {
    if (!form.currentState!.validate()) return;
    final ep = HostEndpoint.parse(host.text, int.parse(port.text.trim()));
    final SshAuth auth = useKey
        ? PrivateKeyAuth(user.text.trim(), keyText.text, passphrase: passphrase.text.isEmpty ? null : passphrase.text)
        : PasswordAuth(user.text.trim(), password.text);
    password.clear();
    passphrase.clear();
    await openTerminal(context, endpoint: ep, auth: auth, title: '${user.text.trim()}@${ep.host}');
  }

  @override
  Widget build(BuildContext context) {
    const mono = TextStyle(fontFamily: 'JetBrainsMono', fontSize: 13);
    return PageFrame(
      title: 'Quick connect',
      subtitle: 'For a one-off connection. Sign-in details are not saved; the server\'s key is, once you trust it (Known hosts). Add a host to connect again with one tap.',
      children: [
        Panel(
          child: Form(
            key: form,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  flex: 3,
                  child: TextFormField(
                    controller: host,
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
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Password'), icon: Icon(Icons.password_rounded)),
                  ButtonSegment(value: true, label: Text('Private key'), icon: Icon(Icons.key_rounded)),
                ],
                selected: {useKey},
                onSelectionChanged: (s) => setState(() => useKey = s.first),
              ),
              const SizedBox(height: Gap.md),
              if (!useKey)
                TextFormField(
                  controller: password,
                  decoration: const InputDecoration(labelText: 'Password'),
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  validator: (v) => (v ?? '').isEmpty ? 'Enter the password' : null,
                )
              else ...[
                TextFormField(
                  controller: keyText,
                  decoration: const InputDecoration(labelText: 'Private key', hintText: '-----BEGIN OPENSSH PRIVATE KEY-----', alignLabelWithHint: true),
                  style: mono,
                  minLines: 3,
                  maxLines: 6,
                  enableSuggestions: false,
                  autocorrect: false,
                  validator: (v) => (v ?? '').contains('PRIVATE KEY-----') ? null : 'Paste an OpenSSH or PEM private key',
                ),
                const SizedBox(height: Gap.md),
                TextFormField(
                  controller: passphrase,
                  decoration: const InputDecoration(labelText: 'Passphrase (if the key has one)'),
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                ),
              ],
              const SizedBox(height: Gap.lg),
              FilledButton.icon(onPressed: _connect, icon: const Icon(Icons.terminal_rounded), label: const Text('Connect')),
            ]),
          ),
        ),
      ],
    );
  }
}
