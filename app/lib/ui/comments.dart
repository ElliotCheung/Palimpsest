import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/glass.dart';
import 'package:paper_clay/lists.dart';
import 'package:paper_clay/tokens.dart';

import '../host.dart';
import '../session.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// What a kind of comment is called, and its icon.
(String, IconData) commentKind(String kind) => switch (kind) {
  'highlight' => ('Highlight', AppIcons.highlight),
  'underline' || 'squiggly' => ('Underline', AppIcons.underline),
  'strike' => ('Struck out', AppIcons.strike),
  'note' => ('Note', AppIcons.note),
  'box' => ('Text box', AppIcons.form),
  'stamp' => ('Stamp', AppIcons.signature),
  'insertion' => ('Insertion', AppIcons.text),
  'attachment' => ('Attached file', AppIcons.document),
  _ => ('Drawing', AppIcons.edit),
};

/// A colour of the file, as the window draws it.
Color fileColor((double, double, double) c) =>
    Color.from(alpha: 1, red: c.$1, green: c.$2, blue: c.$3);

/// "Ann, 3 Mar 2026", as much of it as is known.
String saidBy(Remark remark) {
  final at = remark.at;
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return [
    if (remark.author.trim().isNotEmpty) remark.author.trim(),
    if (at != null) '${at.day} ${months[at.month - 1]} ${at.year}',
  ].join(', ');
}

/// The icon of a comment on a spot of its own colour.
class _KindIcon extends StatelessWidget {
  final PageComment comment;
  const _KindIcon(this.comment);

  @override
  Widget build(BuildContext context) {
    final color = comment.color;
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: color == null
            ? context.well
            : fileColor(color).withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(
        commentKind(comment.kind).$2,
        size: 14,
        color: context.res.textFillColorPrimary,
      ),
    );
  }
}

/// The comments of the file, page after page. One that is pressed is shown on
/// its page and picked.
class CommentsPane extends StatefulWidget {
  final DocSession session;
  const CommentsPane({super.key, required this.session});

  @override
  State<CommentsPane> createState() => _CommentsPaneState();
}

class _CommentsPaneState extends State<CommentsPane> {
  @override
  void initState() {
    super.initState();
    widget.session.addListener(_read);
    _read();
  }

  @override
  void dispose() {
    widget.session.removeListener(_read);
    super.dispose();
  }

  void _read() {
    if (widget.session.locked || widget.session.disposed) return;
    unawaited(widget.session.comments().then((_) {}, onError: (_) {}));
  }

  void _show(PageComment c) {
    widget.session.pick(PickedComment(c));
    widget.session.goTo(c.page, y: c.box.top);
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final comments = session.allCommentsNow;
    if (comments == null) return const SizedBox.shrink();
    if (comments.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          'Nobody has commented on this file yet. Select words to highlight, '
          'underline or strike them out, or add a note from Comment above the '
          'pages. Other PDF readers show them too.',
          style: context.caption,
        ),
      );
    }
    // The heading of each page, then its comments.
    final rows = <Object>[];
    for (final c in comments) {
      if (rows.isEmpty || (rows.last as PageComment).page != c.page) {
        rows.add(c.page);
      }
      rows.add(c);
    }
    final picked = session.picked;
    return SideList(
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final row = rows[i];
        if (row is int) return SideLabel('Page ${row + 1}');
        final c = row as PageComment;
        final (kind, _) = commentKind(c.kind);
        final says = c.text.trim().replaceAll(RegExp(r'\s+'), ' ');
        final on =
            picked is PickedComment &&
            picked.page == c.page &&
            picked.comment.comment == c.comment;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 6, top: 7),
              child: _KindIcon(c),
            ),
            Expanded(
              child: SideItem(
                key: ValueKey('comment-${c.page}-${c.comment}'),
                says.isNotEmpty
                    ? says
                    : c.words.isNotEmpty
                    ? '“${c.words}”'
                    : kind,
                note: [
                  if (saidBy(c.says) case final by when by.isNotEmpty)
                    by
                  else
                    kind,
                  if (c.answers.isNotEmpty) plural(c.answers.length, 'answer'),
                ].join(', '),
                selected: on,
                onPressed: () => _show(c),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The comment that is picked, under the pages: what it says, to be read and
/// changed, its colour, and what was answered.
class CommentPanel extends StatefulWidget {
  final DocSession session;
  final PickedComment picked;
  final VoidCallback? onUndo;
  const CommentPanel({
    super.key,
    required this.session,
    required this.picked,
    this.onUndo,
  });

  @override
  State<CommentPanel> createState() => _CommentPanelState();
}

class _CommentPanelState extends State<CommentPanel> {
  late final _text = TextEditingController(text: widget.picked.draft);
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    if (widget.picked.write) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(CommentPanel old) {
    super.didUpdateWidget(old);
    // The same comment, read again after a change: what is being written stays.
    if (!identical(old.picked, widget.picked)) {
      if (_focus.hasFocus) {
        widget.picked.draft = _text.text;
      } else if (_text.text != widget.picked.draft) {
        _text.text = widget.picked.draft;
      }
    }
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _remove() async {
    final done = await attempt(context, () async {
      await widget.session.removeComment(widget.picked.comment);
      return true;
    });
    if (done == true && mounted) {
      showToast(
        context,
        'Removed the comment',
        actionLabel: 'Undo',
        onAction: widget.onUndo,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final c = widget.picked.comment;
    final may = session.info.mayComment;
    final (kind, icon) = commentKind(c.kind);
    final coloured =
        may && c.mayChange && (c.marks || c.kind == 'note') && c.color != null;
    final by = saidBy(c.says);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          widget.picked.draft = c.text;
          session.pick(null);
        },
        command(LogicalKeyboardKey.enter): () => session.pick(null),
      },
      child: Column(
        key: const ValueKey('comment-panel'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: context.text2),
              const SizedBox(width: 8),
              Text(kind, style: context.bodyStrong),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  [if (by.isNotEmpty) by, 'page ${c.page + 1}'].join('  ·  '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.caption,
                ),
              ),
              if (coloured)
                for (final (name, color) in commentColors)
                  _Swatch(
                    name: name,
                    color: color,
                    selected: _near(color, c.color!),
                    onPressed: () => unawaited(
                      attempt(
                        context,
                        () => session.changeComment(c, color: color),
                      ),
                    ),
                  ),
              if (may && c.mayChange) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: 'Remove the comment',
                  child: IconButton(
                    key: const ValueKey('comment-remove'),
                    icon: const Icon(AppIcons.delete, size: 16),
                    onPressed: _remove,
                  ),
                ),
              ],
              const SizedBox(width: 8),
              Button(
                key: const ValueKey('comment-done'),
                onPressed: () => session.pick(null),
                child: const Text('Done'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (may && c.mayWrite)
            TextBox(
              key: const ValueKey('comment-text'),
              controller: _text,
              focusNode: _focus,
              placeholder: 'Write a comment',
              minLines: 1,
              maxLines: 5,
              decoration: fieldBox(context),
              foregroundDecoration: fieldEdge,
              onChanged: (v) => widget.picked.draft = v,
            )
          else if (c.text.trim().isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 120),
              child: SingleChildScrollView(
                child: SelectableText(c.text.trim(), style: context.body),
              ),
            ),
          if (c.answers.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 120),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final a in c.answers)
                      Padding(
                        padding: const EdgeInsets.only(top: 8, left: 24),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (saidBy(a) case final by when by.isNotEmpty)
                              Text(by, style: context.caption),
                            SelectableText(a.text.trim(), style: context.body),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  static bool _near((double, double, double) a, (double, double, double) b) =>
      (a.$1 - b.$1).abs() + (a.$2 - b.$2).abs() + (a.$3 - b.$3).abs() < 0.03;
}

/// One of the colours a comment can have.
class _Swatch extends StatelessWidget {
  final String name;
  final (double, double, double) color;
  final bool selected;
  final VoidCallback onPressed;
  const _Swatch({
    required this.name,
    required this.color,
    required this.selected,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => Tooltip(
    message: name,
    child: Semantics(
      button: true,
      selected: selected,
      label: name,
      child: HoverButton(
        key: ValueKey('comment-color-$name'),
        onPressed: onPressed,
        builder: (context, states) => FocusBorder(
          focused: states.isFocused,
          child: Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: fileColor(color),
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected
                      ? context.res.textFillColorPrimary
                      : context.stroke,
                  width: selected ? 2 : 1,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// What a comment says, shown beside it while the pointer is over it.
class CommentCard extends StatelessWidget {
  final PageComment comment;
  const CommentCard(this.comment, {super.key});

  @override
  Widget build(BuildContext context) {
    final by = saidBy(comment.says);
    return Container(
      key: const ValueKey('comment-card'),
      constraints: const BoxConstraints(maxWidth: 280),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: context.res.solidBackgroundFillColorTertiary,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: context.stroke),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (by.isNotEmpty)
            Text(by, style: context.fine.copyWith(color: context.text3)),
          Text(
            comment.text.trim(),
            maxLines: 8,
            overflow: TextOverflow.ellipsis,
            style: context.small,
          ),
          if (comment.answers.isNotEmpty)
            Text(
              plural(comment.answers.length, 'answer'),
              style: context.fine.copyWith(color: context.text3),
            ),
        ],
      ),
    );
  }
}
