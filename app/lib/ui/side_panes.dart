import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/assistant.dart';

import '../session.dart';
import '../view_state.dart';
import 'comments.dart';
import 'doc_page.dart' show DocActions;
import 'findings.dart';
import 'page_images.dart';
import 'page_sheet.dart';
import 'review.dart';
import 'side_places.dart';
import 'theme.dart';
import 'widgets/side_tabs.dart';

/// Whether the sidebar and the menus list what an assistant took out of the
/// file: only once there is something, or while the place for it is open.
bool listsExtracted(DocSession session, ViewState view) =>
    session.findings.isNotEmpty || view.view == SideView.extracted;

/// What the sidebar lists of the open file: its pages, its own table of
/// contents, the places the person bookmarked, the comments on it, or what was
/// changed and what an assistant suggests.
class SidePane extends StatelessWidget {
  final DocSession session;
  final DocActions actions;

  /// The pages drawn small.
  final PageImages thumbs;
  final ViewState view;
  const SidePane({
    super.key,
    required this.session,
    required this.actions,
    required this.thumbs,
    required this.view,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([session, view]),
    builder: (context, _) {
      if (session.locked) return const SizedBox.shrink();
      final waiting = session.waiting.length;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
            child: SideTabs<SideView>(
              keyPrefix: 'side-view',
              items: [
                (SideView.pages, AppIcons.pages, 'Pages'),
                (SideView.contents, AppIcons.outline, 'Contents'),
                (SideView.bookmarks, AppIcons.bookmark, 'Bookmarks'),
                (SideView.comments, AppIcons.comment, 'Comments'),
                (
                  SideView.changes,
                  AppIcons.history,
                  waiting == 0 ? 'Changes' : 'Changes ($waiting)',
                ),
                if (listsExtracted(session, view))
                  (SideView.extracted, AppIcons.table, 'Extracted'),
              ],
              waiting: {
                SideView.changes: waiting,
                SideView.extracted: session.findings
                    .where((f) => !f.seen)
                    .length,
              },
              selected: view.view,
              onChanged: (v) => view.view = v,
            ),
          ),
          Expanded(
            child: switch (view.view) {
              SideView.pages => _Pages(session: session, thumbs: thumbs),
              SideView.contents => ContentsPane(
                session: session,
                actions: actions,
              ),
              SideView.bookmarks => BookmarksPane(
                session: session,
                actions: actions,
              ),
              SideView.comments => CommentsPane(session: session),
              SideView.changes => _Changes(session: session, view: view),
              SideView.extracted => FindingsPane(
                session: session,
                view: view,
                actions: actions,
              ),
            },
          ),
        ],
      );
    },
  );
}

class _Pages extends StatefulWidget {
  final DocSession session;
  final PageImages thumbs;
  const _Pages({required this.session, required this.thumbs});

  @override
  State<_Pages> createState() => _PagesState();
}

class _PagesState extends State<_Pages> {
  static const _width = 132.0, _label = 22.0, _gap = 12.0;

  final _scroll = ScrollController();
  int? _shown;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// The list goes along with the pages: the one in view is in it.
  void _follow(int page) {
    if (_shown == page) return;
    final first = _shown == null;
    _shown = page;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final sizes = widget.session.info.sizes;
      double high(int i) =>
          sizes[i].$2 * (_width / sizes[i].$1) + _label + _gap;
      var top = 4.0;
      for (var i = 0; i < page; i++) {
        top += high(i);
      }
      final view = _scroll.position;
      final under = top + high(page) - view.viewportDimension;
      final to = top < view.pixels
          ? top
          : under > view.pixels
          ? under
          : view.pixels;
      if (to == view.pixels) return;
      final target = to.clamp(0.0, view.maxScrollExtent);
      first
          ? _scroll.jumpTo(target)
          : unawaited(
              _scroll.animateTo(
                target,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOut,
              ),
            );
    });
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session, thumbs = widget.thumbs;
    final sizes = session.info.sizes;
    _follow(session.page);
    return ListView.builder(
      key: const PageStorageKey('side-pages'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
      itemCount: sizes.length,
      itemExtentBuilder: (i, _) =>
          sizes[i].$2 * (_width / sizes[i].$1) + _label + _gap,
      itemBuilder: (context, i) {
        final on = i == session.page;
        return Semantics(
          button: true,
          selected: on,
          label: 'Page ${i + 1}',
          child: HoverButton(
            key: ValueKey('thumb-$i'),
            onPressed: () => session.goTo(i),
            builder: (context, states) => Column(
              children: [
                Container(
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: on
                          ? context.accent
                          : states.isHovered
                          ? context.stroke
                          : noColor,
                      width: 2,
                    ),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: PageThumb(
                    session: session,
                    images: thumbs,
                    page: i,
                    width: _width - 8,
                  ),
                ),
                SizedBox(
                  height: _label - 4,
                  child: Center(
                    child: Text(
                      '${i + 1}',
                      style: context.fine.copyWith(
                        color: on ? context.accent : context.text3,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// What an assistant suggests and waits for, then the steps taken on the
/// file so far.
class _Changes extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  const _Changes({required this.session, required this.view});

  @override
  Widget build(BuildContext context) {
    final waiting = session.waiting;
    final steps = session.steps;
    final standing = session.stepsStanding;
    final settled = [
      for (final s in session.suggestions.reversed)
        if (s.state == SuggestionState.stale) s,
    ];
    if (waiting.isEmpty && steps.isEmpty && settled.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          'Nothing has been changed in this file yet. Each change you make '
          'is listed here, and Undo takes the last one back.',
          style: context.caption,
        ),
      );
    }
    return ListView(
      key: const PageStorageKey('side-changes'),
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
      children: [
        if (waiting.isNotEmpty) ...[
          SideLabel(
            'Suggested',
            trailing: waiting.length > 1
                ? HyperlinkButton(
                    key: const ValueKey('accept-all'),
                    onPressed: () => acceptAllSuggestions(context, session),
                    child: Text('Accept all ${waiting.length}'),
                  )
                : null,
          ),
          for (final s in waiting)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GestureDetector(
                onTap: () => reviewSuggestion(session, view, s),
                child: AgentProposal(
                  key: ValueKey('suggestion-${s.id}'),
                  title: '${s.summary} (page ${s.page + 1})',
                  reason: s.reason,
                  actions: [
                    FilledButton(
                      key: ValueKey('accept-${s.id}'),
                      onPressed: () => acceptSuggestion(context, session, s),
                      child: const Text('Accept'),
                    ),
                    Button(
                      key: ValueKey('dismiss-${s.id}'),
                      onPressed: () => session.dismiss(s),
                      child: const Text('Dismiss'),
                    ),
                  ],
                  child: suggestionBody(context, s, lines: 12),
                ),
              ),
            ),
        ],
        for (final s in settled)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Hint(
              '${s.summary} (page ${s.page + 1}) no longer fitted: ${s.note ?? 'the page had changed.'}',
              icon: AppIcons.warning,
              tone: ChipTone.warn,
            ),
          ),
        if (steps.isNotEmpty) ...[
          const SideLabel('Steps so far'),
          for (final (i, step) in steps.indexed.toList().reversed)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 3, 8, 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: step.by == you
                        ? Icon(
                            i < standing ? AppIcons.accept : AppIcons.undo,
                            size: 12,
                            color: context.text3,
                          )
                        : const AgentMark(size: 13),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      [
                        step.words,
                        if (step.by != you) 'suggested by ${step.by}',
                        if (i >= standing) 'undone',
                      ].join(', '),
                      style: context.small.copyWith(
                        color: i < standing ? null : context.text3,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ],
    );
  }
}
