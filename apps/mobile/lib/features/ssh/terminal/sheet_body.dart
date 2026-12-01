import 'package:flutter/material.dart';
import '../../../shared/components.dart';

/// Body for an SSH bottom sheet with text fields. The whole sheet sits
/// above the keyboard, so the field being typed in stays visible, even with
/// large system text. The content scrolls, and [footer] (the main action)
/// stays pinned under it, never hidden by the keyboard.
class SheetBody extends StatelessWidget {
  const SheetBody({super.key, required this.children, this.footer});
  final List<Widget> children;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(Gap.xl, 0, Gap.xl, footer == null ? Gap.xl + MediaQuery.paddingOf(context).bottom : Gap.sm),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ),
        // Above the gesture bar too (padding is 0 while the keyboard is up).
        if (footer != null) Padding(padding: EdgeInsets.fromLTRB(Gap.xl, Gap.sm, Gap.xl, Gap.lg + MediaQuery.paddingOf(context).bottom), child: footer),
      ]),
    );
  }
}
