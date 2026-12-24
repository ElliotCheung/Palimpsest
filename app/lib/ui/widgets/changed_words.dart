import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/tokens.dart';

import '../theme.dart';

/// What a suggestion would change, in the words around it: what goes struck
/// through, what comes in its place marked.
class ChangedWords extends StatelessWidget {
  final String before, after;
  const ChangedWords(this.before, this.after, {super.key});

  /// How many of the words on each side that stay are shown.
  static const _around = 6;

  /// [text] in pieces: words with the space after them, and each letter of a
  /// script written without spaces.
  static List<String> _pieces(String text) => [
    for (final m in RegExp(
      r'[\u2E80-\uD7FF\uF900-\uFFEF]|[^\s\u2E80-\uD7FF\uF900-\uFFEF]+\s*|\s+',
    ).allMatches(text))
      m[0]!,
  ];

  @override
  Widget build(BuildContext context) {
    final was = _pieces(before), now = _pieces(after);
    var head = 0, tail = 0;
    while (head < was.length && head < now.length && was[head] == now[head]) {
      head++;
    }
    while (tail < was.length - head &&
        tail < now.length - head &&
        was[was.length - 1 - tail].trim() ==
            now[now.length - 1 - tail].trim()) {
      tail++;
    }
    final gone = was.sublist(head, was.length - tail).join();
    final come = now.sublist(head, now.length - tail).join();
    final lead = now.sublist(0, head), rest = now.sublist(now.length - tail);
    return Text.rich(
      TextSpan(
        style: context.small,
        children: [
          if (lead.length > _around) const TextSpan(text: '… '),
          TextSpan(
            text: lead
                .sublist(lead.length > _around ? lead.length - _around : 0)
                .join(),
          ),
          if (gone.isNotEmpty)
            TextSpan(
              text: gone,
              style: TextStyle(
                color: context.text3,
                decoration: TextDecoration.lineThrough,
              ),
            ),
          if (gone.isNotEmpty && come.isNotEmpty && !gone.endsWith(' '))
            const TextSpan(text: ' '),
          if (come.isNotEmpty)
            TextSpan(
              text: come,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                backgroundColor: context.agentSoft,
              ),
            ),
          TextSpan(text: rest.take(_around).join()),
          if (rest.length > _around) const TextSpan(text: '…'),
        ],
      ),
    );
  }
}
