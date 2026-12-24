import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/agent.dart';
import 'package:paper_clay/lists.dart';
import 'package:paper_clay/tokens.dart';

import '../session.dart';
import '../view_state.dart';
import 'dialogs.dart';
import 'page_images.dart';
import 'page_sheet.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// What the sidebar lists of the open file: its pages, its own table of
/// contents, or what was changed and what an assistant suggests.
class SidePane extends StatelessWidget {
  final DocSession session;

  /// The pages drawn small.
  final PageImages thumbs;
  final ViewState view;
  const SidePane({
    super.key,
    required this.session,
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
            child: Segmented<SideView>(
              keyPrefix: 'side-view',
              items: [
                (SideView.pages, 'Pages'),
                (SideView.contents, 'Contents'),
                (
                  SideView.changes,
                  waiting == 0 ? 'Changes' : 'Changes ($waiting)',
                ),
              ],
              selected: view.view,
              onChanged: (v) => view.view = v,
            ),
          ),
          Expanded(
            child: switch (view.view) {
              SideView.pages => _Pages(session: session, thumbs: thumbs),
              SideView.contents => _Contents(session: session),
              SideView.changes => _Changes(session: session),
            },
          ),
        ],
      );
    },
  );
}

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

class _Contents extends StatefulWidget {
  final DocSession session;
  const _Contents({required this.session});

  @override
  State<_Contents> createState() => _ContentsState();
}

class _ContentsState extends State<_Contents> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.session.outline().then((_) {}, onError: (_) {}));
  }

  @override
  Widget build(BuildContext context) {
    final outline = widget.session.outlineNow;
    if (outline == null) return const SizedBox.shrink();
    if (outline.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          'This file has no table of contents of its own.',
          style: context.caption,
        ),
      );
    }
    final rows = <(OutlineItem, int)>[];
    void add(List<OutlineItem> items, int depth) {
      for (final item in items) {
        rows.add((item, depth));
        add(item.children, depth + 1);
      }
    }

    add(outline, 0);
    return SideList(
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final (item, depth) = rows[i];
        return Padding(
          padding: EdgeInsets.only(left: 12.0 * depth.clamp(0, 4)),
          child: SideRow(
            item.title,
            trailing: item.page < 0
                ? null
                : Text('${item.page + 1}', style: context.fine),
            selected: false,
            onPressed: item.page < 0
                ? null
                : () => widget.session.goTo(item.page, y: item.y),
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
  const _Changes({required this.session});

  Future<void> _accept(BuildContext context, Suggestion s) async {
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

  /// One that cannot be made does not keep the others back: it goes on
  /// waiting, and what stood in its way is said at the end.
  Future<void> _acceptAll(BuildContext context) async {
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
                    onPressed: () => _acceptAll(context),
                    child: Text('Accept all ${waiting.length}'),
                  )
                : null,
          ),
          for (final s in waiting)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GestureDetector(
                onTap: () => session.goTo(s.page, y: s.where?.top),
                child: AgentProposal(
                  key: ValueKey('suggestion-${s.id}'),
                  title: '${s.summary} (page ${s.page + 1})',
                  reason: s.reason,
                  actions: [
                    FilledButton(
                      key: ValueKey('accept-${s.id}'),
                      onPressed: () => _accept(context, s),
                      child: const Text('Accept'),
                    ),
                    Button(
                      key: ValueKey('dismiss-${s.id}'),
                      onPressed: () => session.dismiss(s),
                      child: const Text('Dismiss'),
                    ),
                  ],
                  child: s.kind == 'add' && s.after != null
                      ? Text(s.after!, style: context.small)
                      : (s.kind == 'text' || s.kind == 'paragraph') &&
                            s.before != null
                      ? ChangedWords(s.before!, s.after ?? '')
                      : null,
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
