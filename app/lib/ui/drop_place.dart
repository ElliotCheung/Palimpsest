import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;

import 'theme.dart';

/// Says what comes of letting go of what is held over the window, for as long
/// as it is. What is on the page still shows, because a picture is put where it
/// is let go.
class DropPlace extends StatelessWidget {
  final ValueListenable<bool> over;

  /// Whether a file is open, that a picture can be put into.
  final bool open;
  final Widget child;
  const DropPlace({
    super.key,
    required this.over,
    required this.open,
    required this.child,
  });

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
                    color: context.chrome.withValues(alpha: .6),
                    border: Border.all(color: context.accent, width: 2),
                    borderRadius: Metrics.overlayRadius,
                  ),
                  child: Text(
                    open
                        ? 'Let go to open a PDF, or to put a picture here'
                        : 'Let go to open it',
                    textAlign: TextAlign.center,
                    style: context.serif(28),
                  ),
                ),
        ),
      ),
    ],
  );
}
