import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;

import 'theme.dart';

/// Says that what is held over the window can be let go there, for as long as
/// it is.
class DropPlace extends StatelessWidget {
  final ValueListenable<bool> over;
  final Widget child;
  const DropPlace({super.key, required this.over, required this.child});

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      child,
      IgnorePointer(
        child: ValueListenableBuilder(
          valueListenable: over,
          builder: (context, over, _) => !over
              ? const SizedBox.shrink()
              : Container(
                  key: const ValueKey('drop-place'),
                  margin: const EdgeInsets.all(8),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: context.chrome.withValues(alpha: .72),
                    border: Border.all(color: context.accent, width: 2),
                    borderRadius: Metrics.overlayRadius,
                  ),
                  child: Text(
                    'Let go to put it here',
                    style: context.serif(28),
                  ),
                ),
        ),
      ),
    ],
  );
}
