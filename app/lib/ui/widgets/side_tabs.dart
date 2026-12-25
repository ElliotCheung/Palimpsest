import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/glass.dart';

import '../theme.dart';
import 'kit.dart';

/// What one narrow pane can show, when there is more of it than names fit in a
/// row: an icon for each, and the name of the one that is shown. It looks like
/// the kit's [Segmented], which takes names alone.
class SideTabs<T> extends StatelessWidget {
  final List<(T, IconData, String)> items;
  final T selected;
  final ValueChanged<T> onChanged;

  /// How much waits for the person in some of them.
  final Map<T, int> waiting;

  /// Keys items as `ValueKey('$keyPrefix-$value')`.
  final String keyPrefix;
  const SideTabs({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    required this.keyPrefix,
    this.waiting = const {},
  });

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(2),
    decoration: BoxDecoration(
      color: context.well,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      children: [
        for (final (value, icon, name) in items)
          value == selected
              ? Expanded(child: _tab(context, value, icon, name))
              : _tab(context, value, icon, name),
      ],
    ),
  );

  Widget _tab(BuildContext context, T value, IconData icon, String name) {
    final on = value == selected;
    final color = on ? context.res.textFillColorPrimary : context.text2;
    final tab = Semantics(
      selected: on,
      label: name,
      child: HoverButton(
        key: ValueKey('$keyPrefix-$value'),
        onPressed: () => onChanged(value),
        builder: (context, states) => FocusBorder(
          focused: states.isFocused,
          child: Container(
            constraints: BoxConstraints(
              minHeight: 28,
              minWidth: items.length > 5 ? 28 : 34,
            ),
            padding: EdgeInsets.symmetric(horizontal: items.length > 5 ? 4 : 6),
            decoration: BoxDecoration(
              color: on
                  ? context.plate
                  : states.isHovered
                  ? context.subtle
                  : null,
              borderRadius: BorderRadius.circular(6),
              border: on ? Border.all(color: context.stroke) : null,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 16, color: color),
                if (on) ...[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.caption.copyWith(
                        fontSize: 12.5,
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ] else if (waiting[value] case final count? when count > 0) ...[
                  const SizedBox(width: 3),
                  Text(
                    '$count',
                    style: context.caption.copyWith(
                      color: context.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return on ? tab : Tooltip(message: name, child: tab);
  }
}
