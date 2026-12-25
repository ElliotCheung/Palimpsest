import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:palimpsest_core/palimpsest_core.dart' show EngineError;
import 'package:paper_clay/agent_work.dart';
import 'package:paper_clay/glass.dart';
import 'package:paper_clay/tokens.dart';

import '../host.dart';
import '../session.dart';
import '../view_state.dart';
import 'dialogs.dart';
import 'widgets/changed_words.dart';
import 'widgets/common.dart';

/// What a suggestion would change, to be read before it is decided: the words
/// before and after, what a comment would say, the entries of the contents.
/// Null when its title says it all.
Widget? suggestionBody(BuildContext context, Suggestion s, {int lines = 6}) {
  Widget said(String text) => Text(
    text,
    maxLines: lines,
    overflow: TextOverflow.ellipsis,
    style: context.small,
  );
  final before = s.before, after = s.after;
  return switch (s.kind) {
    'add' when after != null => said(after),
    'text' ||
    'paragraph' when before != null => ChangedWords(before, after ?? ''),
    'comment' when before != null && after != null => ChangedWords(
      before,
      after,
    ),
    'comment' when after != null => said(after),
    'contents' when s.change['list'] != null && after != null => said(after),
    _ => null,
  };
}

/// Makes the change [s] suggests, and says so when it no longer fits.
Future<void> acceptSuggestion(
  BuildContext context,
  DocSession session,
  Suggestion s,
) async {
  await attempt(context, () => session.accept(s));
  if (!context.mounted) return;
  if (s.state == SuggestionState.stale) {
    notify(
      context,
      'That suggestion no longer fits',
      message: s.note,
      severity: InfoBarSeverity.warning,
    );
  }
}

/// Makes every change that waits. One that cannot be made does not keep the
/// others back: it goes on waiting, and what stood in its way is said at the
/// end.
Future<void> acceptAllSuggestions(
  BuildContext context,
  DocSession session,
) async {
  var stale = 0;
  final refused = <String>[];
  for (final s in session.waiting) {
    try {
      await session.accept(s);
    } catch (e) {
      refused.add('${s.summary}: ${e is EngineError ? e.message : e}');
    }
    if (!context.mounted) return;
    if (s.state == SuggestionState.stale) stale++;
  }
  if (stale == 0 && refused.isEmpty) return;
  notify(
    context,
    [
      if (refused.isNotEmpty)
        '${plural(refused.length, 'suggestion')} could not be made',
      if (stale > 0) '${plural(stale, 'suggestion')} no longer fitted',
    ].join(', '),
    message: [
      ...refused.take(3),
      if (stale > 0) 'Where the text had changed nothing was changed.',
    ].join('\n'),
    severity: InfoBarSeverity.warning,
  );
}

/// The suggestions in the order they stand in the file, which is the order
/// they are gone through in.
List<Suggestion> inOrder(DocSession session) =>
    [...session.waiting]..sort((a, b) {
      final pages = a.page.compareTo(b.page);
      if (pages != 0) return pages;
      return (a.where?.top ?? 0).compareTo(b.where?.top ?? 0);
    });

/// Goes to [s] on its page and puts it in the bar at the foot.
void reviewSuggestion(DocSession session, ViewState view, Suggestion s) {
  view.review = s.id;
  if (session.picked != null) session.pick(null);
  session.goTo(s.page, y: s.where?.top);
}

/// The suggestion before or after the one in the bar.
void stepReview(DocSession session, ViewState view, int by) {
  final all = inOrder(session);
  if (all.isEmpty) return;
  final at = all.indexWhere((s) => s.id == view.review);
  reviewSuggestion(
    session,
    view,
    all[at < 0 ? 0 : (at + by).clamp(0, all.length - 1)],
  );
}

/// Accepts or dismisses the suggestion in the bar, and goes on to the next.
Future<void> decideReview(
  BuildContext context,
  DocSession session,
  ViewState view, {
  required bool accept,
}) async {
  final all = inOrder(session);
  final at = all.indexWhere((s) => s.id == view.review);
  if (at < 0) return;
  final s = all[at];
  if (accept) {
    await acceptSuggestion(context, session, s);
    // It could not be made and waits on: it stays in the bar.
    if (s.waiting) return;
  } else {
    session.dismiss(s);
  }
  if (session.disposed) return;
  final next = all.skip(at + 1).where((s) => s.waiting).firstOrNull;
  final left = inOrder(session);
  if (left.isEmpty) {
    view.review = null;
  } else {
    reviewSuggestion(session, view, next ?? left.first);
  }
}

/// At the foot of the pages while an assistant's suggestions wait: first how
/// many there are, then one after another, each beside its place on the page.
class ReviewBar extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  const ReviewBar({super.key, required this.session, required this.view});

  @override
  Widget build(BuildContext context) {
    final all = inOrder(session);
    if (all.isEmpty) return const SizedBox.shrink();
    final at = all.indexWhere((s) => s.id == view.review);
    if (at < 0) {
      if (all.every((s) => view.putOff.contains(s.id))) {
        return const SizedBox.shrink();
      }
      return GlassFoot(
        child: AgentReview(
          key: const ValueKey('review-start'),
          title:
              '${all.first.by} suggests ${all.length == 1 ? 'a change' : plural(all.length, 'change')}',
          reason: 'Nothing in the file changes before you accept it.',
          actions: [
            FilledButton(
              key: const ValueKey('review-go'),
              onPressed: () => reviewSuggestion(session, view, all.first),
              child: Text(all.length == 1 ? 'Look at it' : 'Go through them'),
            ),
          ],
          onClose: () => view.putOffReview(all.map((s) => s.id)),
        ),
      );
    }
    final s = all[at];
    return GlassFoot(
      child: AgentReview(
        key: const ValueKey('review'),
        title: s.summary,
        at: at + 1,
        of: all.length,
        where: 'Page ${s.page + 1}',
        reason: s.reason,
        onBack: at > 0 ? () => stepReview(session, view, -1) : null,
        onNext: at + 1 < all.length ? () => stepReview(session, view, 1) : null,
        onClose: () => view.putOffReview(all.map((s) => s.id)),
        actions: [
          Button(
            key: const ValueKey('review-dismiss'),
            onPressed: () =>
                unawaited(decideReview(context, session, view, accept: false)),
            child: const Text('Dismiss'),
          ),
          Tooltip(
            message: shortcut('Ctrl Enter'),
            child: FilledButton(
              key: const ValueKey('review-accept'),
              onPressed: () =>
                  unawaited(decideReview(context, session, view, accept: true)),
              child: const Text('Accept'),
            ),
          ),
        ],
        child: suggestionBody(context, s, lines: 3),
      ),
    );
  }
}
