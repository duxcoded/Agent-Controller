import 'package:flutter/material.dart';
import '../../../shared/components.dart';

/// One look for "something could not be read" on every SSH screen: the
/// message in the error colour, and "Try again" when trying again can help.
class SshErrorPanel extends StatelessWidget {
  const SshErrorPanel(this.message, {super.key, this.onRetry});
  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    return Panel(
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(padding: const EdgeInsets.only(top: 2), child: Icon(Icons.error_outline_rounded, size: 20, color: c.error)),
        const SizedBox(width: Gap.sm),
        Expanded(child: Text(message, style: t.bodyMedium?.copyWith(color: c.error))),
        if (onRetry != null) TextButton(onPressed: onRetry, child: const Text('Try again')),
      ]),
    );
  }
}
