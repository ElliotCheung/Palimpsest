import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/tokens.dart';

import '../session.dart';
import '../view_state.dart';
import 'dialogs.dart';
import 'page_images.dart';
import 'theme.dart';
import 'viewer.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// What the window can do with the open file, for the bars and panels that
/// offer it. The shell owns each, so a button and its shortcut do the same.
class DocActions {
  final Future<void> Function() save,
      saveCopy,
      saveProtected,
      close,
      undo,
      redo;
  final VoidCallback facts, ownerPassword, copy;
  final Future<void> Function(Picked picked) removePicked;
  final Future<void> Function(PickedDrawing picked) replacePicture;
  final ValueChanged<String> openAddress;
  final ValueChanged<Suggestion> showSuggestion;
  const DocActions({
    required this.save,
    required this.saveCopy,
    required this.saveProtected,
    required this.close,
    required this.undo,
    required this.redo,
    required this.facts,
    required this.ownerPassword,
    required this.copy,
    required this.removePicked,
    required this.replacePicture,
    required this.openAddress,
    required this.showSuggestion,
  });
}

/// The open file: its tool bar, the pages, and under them what can be done
/// with whatever is picked.
class DocPage extends StatelessWidget {
  final DocSession session;
  final PageImages images;
  final ViewState view;
  final DocActions actions;
  const DocPage({
    super.key,
    required this.session,
    required this.images,
    required this.view,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([session, view]),
    builder: (context, _) {
      if (session.locked) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Bar(session: session, view: view, actions: actions),
            Expanded(child: _Locked(session: session)),
          ],
        );
      }
      final info = session.info;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Bar(session: session, view: view, actions: actions),
          if (view.findOpen) _FindBar(session: session, view: view),
          if (session.tool == Tool.edit && !info.mayChange)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Notice(
                key: const ValueKey('notice-restricted'),
                tone: ChipTone.warn,
                icon: AppIcons.lock,
                title: const Text(
                  'The owner of this file does not allow changes',
                ),
                content: const Text(
                  'You can read it and search it. With the owner password, '
                  'changes can be made.',
                ),
                action: Button(
                  onPressed: actions.ownerPassword,
                  child: const Text('Enter the owner password'),
                ),
              ),
            ),
          Expanded(
            child: DocViewer(
              session: session,
              images: images,
              view: view,
              onAddress: actions.openAddress,
              onSuggestion: actions.showSuggestion,
              onTyped: (typed, kept) => _typed(context, typed, kept),
            ),
          ),
          _PickedPanel(session: session, actions: actions),
        ],
      );
    },
  );
}

/// The bar over the pages: the tool in hand, undo and redo, how large the
/// pages are, and what to do with the file.
class _Bar extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  final DocActions actions;
  const _Bar({
    required this.session,
    required this.view,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final locked = session.locked;
    final last = session.lastStep, next = session.nextStep;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
      decoration: BoxDecoration(
        color: context.pageFill,
        border: Border(bottom: BorderSide(color: context.divider)),
      ),
      child: Row(
        children: [
          if (!view.sidebarOpen) ...[
            SidebarToggle(onPressed: () => view.sidebarOpen = true),
            const SizedBox(width: 4),
          ],
          SizedBox(
            width: 168,
            child: Segmented<Tool>(
              keyPrefix: 'tool',
              items: const [(Tool.read, 'Read'), (Tool.edit, 'Edit')],
              selected: session.tool,
              onChanged: locked ? null : (tool) => session.tool = tool,
            ),
          ),
          const SizedBox(width: 8),
          Tooltip(
            message: last == null
                ? 'Nothing to undo'
                : 'Undo: ${last.words} (Ctrl Z)',
            child: IconButton(
              key: const ValueKey('bar-undo'),
              icon: const Icon(AppIcons.undo, size: 16),
              onPressed: session.canUndo ? actions.undo : null,
            ),
          ),
          Tooltip(
            message: next == null
                ? 'Nothing to put back'
                : 'Put back: ${next.words} (Ctrl Y)',
            child: IconButton(
              key: const ValueKey('bar-redo'),
              icon: const Icon(AppIcons.redo, size: 16),
              onPressed: session.canRedo ? actions.redo : null,
            ),
          ),
          const SizedBox(width: 8),
          if (!locked) ...[
            Tooltip(
              message: 'Smaller (Ctrl −)',
              child: IconButton(
                icon: const Icon(AppIcons.zoom_out, size: 16),
                onPressed: () => view.zoomTo(view.shownZoom.value / 1.2),
              ),
            ),
            ValueListenableBuilder<double>(
              valueListenable: view.shownZoom,
              builder: (context, zoom, _) => Tooltip(
                message: view.fitWidth
                    ? 'The page fills the width of the window'
                    : 'Fit the page to the width of the window (Ctrl 0)',
                child: HyperlinkButton(
                  key: const ValueKey('bar-zoom'),
                  onPressed: view.fit,
                  child: Text(
                    '${(zoom * 100).round()}%',
                    style: context.caption,
                  ),
                ),
              ),
            ),
            Tooltip(
              message: 'Larger (Ctrl +)',
              child: IconButton(
                icon: const Icon(AppIcons.zoom_in, size: 16),
                onPressed: () => view.zoomTo(view.shownZoom.value * 1.2),
              ),
            ),
          ],
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                locked
                    ? session.name
                    : '${session.name}  ·  page ${session.page + 1} of ${session.pageCount}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: context.caption,
              ),
            ),
          ),
          ValueListenableBuilder<String?>(
            valueListenable: session.busy,
            builder: (context, busy, _) => busy == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: ProgressRing(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Text('$busy…', style: context.caption),
                      ],
                    ),
                  ),
          ),
          if (!locked) ...[
            Tooltip(
              message: 'Find words in the file (Ctrl F)',
              child: IconButton(
                key: const ValueKey('bar-find'),
                icon: const Icon(AppIcons.search, size: 16),
                onPressed: view.find,
              ),
            ),
            const SizedBox(width: 4),
            DropDownButton(
              key: const ValueKey('bar-file'),
              title: const Text('File'),
              items: [
                MenuFlyoutItem(
                  leading: const Icon(AppIcons.save_copy, size: 16),
                  text: const Text('Save a copy…'),
                  onPressed: actions.saveCopy,
                ),
                MenuFlyoutItem(
                  leading: const Icon(AppIcons.key, size: 16),
                  text: const Text('Save with other protection…'),
                  onPressed: actions.saveProtected,
                ),
                MenuFlyoutItem(
                  leading: const Icon(AppIcons.info, size: 16),
                  text: const Text('File facts'),
                  onPressed: actions.facts,
                ),
                const MenuFlyoutSeparator(),
                MenuFlyoutItem(
                  leading: const Icon(AppIcons.cancel, size: 16),
                  text: const Text('Close this file'),
                  onPressed: actions.close,
                ),
              ],
            ),
            const SizedBox(width: 8),
            Tooltip(
              message: session.changed
                  ? 'Save the changes to ${session.name} (Ctrl S)'
                  : 'Nothing has changed since the file was saved',
              child: FilledButton(
                key: const ValueKey('bar-save'),
                onPressed: session.changed ? actions.save : null,
                child: iconLabel(AppIcons.save, 'Save'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Words to find, how many places they were found in, and the way from one
/// to the next.
class _FindBar extends StatefulWidget {
  final DocSession session;
  final ViewState view;
  const _FindBar({required this.session, required this.view});

  @override
  State<_FindBar> createState() => _FindBarState();
}

class _FindBarState extends State<_FindBar> {
  late final _text = TextEditingController(text: widget.session.query);
  final _focus = FocusNode();
  Timer? _typing;
  int _asked = -1;

  @override
  void dispose() {
    _typing?.cancel();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _search() => unawaited(
    widget.session.search(_text.text).catchError((Object e) {
      if (mounted) refused(context, e);
    }),
  );

  void _close() {
    unawaited(widget.session.search(''));
    widget.view.findOpen = false;
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    if (_asked != widget.view.findAsked) {
      _asked = widget.view.findAsked;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _focus.requestFocus();
        _text.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _text.text.length,
        );
      });
    }
    final hits = session.hits.length;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
      decoration: BoxDecoration(
        color: context.pageFill,
        border: Border(bottom: BorderSide(color: context.divider)),
      ),
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
        child: Row(
          children: [
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: TextBox(
                  key: const ValueKey('find-field'),
                  controller: _text,
                  focusNode: _focus,
                  placeholder: 'Words to find in the file',
                  decoration: fieldBox(context),
                  foregroundDecoration: fieldEdge,
                  onChanged: (_) {
                    _typing?.cancel();
                    _typing = Timer(const Duration(milliseconds: 250), _search);
                  },
                  onSubmitted: (_) {
                    _typing?.cancel();
                    if (_text.text.trim() == session.query && hits > 0) {
                      session.nextHit();
                    } else {
                      _search();
                    }
                    _focus.requestFocus();
                  },
                ),
              ),
            ),
            const SizedBox(width: 12),
            Text(
              key: const ValueKey('find-count'),
              session.query.isEmpty
                  ? ''
                  : hits == 0
                  ? 'Not found'
                  : '${session.hitAt + 1} of $hits${session.moreHits ? ' and more' : ''}',
              style: context.caption,
            ),
            const SizedBox(width: 8),
            Tooltip(
              message: 'The one before (Shift F3)',
              child: IconButton(
                icon: const Icon(AppIcons.up, size: 14),
                onPressed: hits == 0 ? null : () => session.nextHit(-1),
              ),
            ),
            Tooltip(
              message: 'The next one (F3)',
              child: IconButton(
                icon: const Icon(AppIcons.down, size: 14),
                onPressed: hits == 0 ? null : session.nextHit,
              ),
            ),
            const Spacer(),
            Tooltip(
              message: 'Close (Esc)',
              child: IconButton(
                icon: const Icon(AppIcons.cancel, size: 14),
                onPressed: _close,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A file that needs its password: the one thing to do is to type it.
class _Locked extends StatefulWidget {
  final DocSession session;
  const _Locked({required this.session});

  @override
  State<_Locked> createState() => _LockedState();
}

class _LockedState extends State<_Locked> {
  final _password = TextEditingController();
  String? _problem;
  bool _working = false;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_password.text.isEmpty || _working) return;
    setState(() {
      _working = true;
      _problem = null;
    });
    try {
      await widget.session.unlock(_password.text);
    } on EngineError catch (e) {
      if (!mounted) return;
      setState(() {
        _problem = e.code == 'wrong-password'
            ? 'That password does not open this file. Check it and try again.'
            : e.message;
        _working = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 440),
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Icon(AppIcons.lock, size: 40, color: context.text2),
            const SizedBox(height: 16),
            Text(
              'This file is locked',
              textAlign: TextAlign.center,
              style: context.serif(26),
            ),
            const SizedBox(height: 8),
            Text(
              'Type its password to open ${widget.session.name}. Palimpsest uses '
              'it for this file only and does not keep it.',
              textAlign: TextAlign.center,
              style: context.bodySecondary,
            ),
            const SizedBox(height: 20),
            PasswordBox(
              key: const ValueKey('locked-password'),
              controller: _password,
              autofocus: true,
              placeholder: 'Password',
              onSubmitted: (_) => _open(),
              onChanged: (_) => setState(() {}),
            ),
            if (_problem != null) ...[
              const SizedBox(height: 10),
              Hint(_problem!, icon: AppIcons.warning, tone: ChipTone.warn),
            ],
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                key: const ValueKey('locked-open'),
                onPressed: _password.text.isEmpty || _working ? null : _open,
                child: const Text('Open'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Under the pages: what is picked, and what can be done with it. Nothing
/// when nothing is.
class _PickedPanel extends StatelessWidget {
  final DocSession session;
  final DocActions actions;
  const _PickedPanel({required this.session, required this.actions});

  @override
  Widget build(BuildContext context) {
    final picked = session.picked;
    final typing = session.typing;
    if (picked == null && typing == null) return const SizedBox.shrink();
    return Container(
      key: const ValueKey('picked-panel'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: context.card,
        border: Border(top: BorderSide(color: context.stroke)),
        boxShadow: const [
          BoxShadow(color: liftShadow, blurRadius: 4, offset: Offset(0, -1)),
        ],
      ),
      child: switch (picked) {
        null => _TypingBar(session: session, typing: typing!),
        PickedLine() => _LineEditor(
          // A line that changed under it is a new line to edit.
          key: ValueKey(
            'line-${picked.page}-${picked.line.line}-${picked.line.text}',
          ),
          session: session,
          picked: picked,
          actions: actions,
        ),
        PickedDrawing() => _DrawingPanel(
          session: session,
          picked: picked,
          actions: actions,
        ),
        PickedField() => _FieldEditor(
          key: ValueKey(
            'field-${picked.page}-${picked.field.widget}-${picked.field.value}',
          ),
          session: session,
          picked: picked,
        ),
        PickedText() => _SelectionBar(
          session: session,
          picked: picked,
          actions: actions,
        ),
      },
    );
  }
}

/// Shown under the pages while a paragraph is typed in: what it is set in,
/// anything the person should know, and the two ways out.
class _TypingBar extends StatelessWidget {
  final DocSession session;
  final Typing typing;
  const _TypingBar({required this.session, required this.typing});

  @override
  Widget build(BuildContext context) {
    final model = session.modelNow(typing.page);
    final line =
        model != null &&
            typing.para.lines.isNotEmpty &&
            typing.para.lines.first < model.lines.length
        ? model.lines[typing.para.lines.first]
        : null;
    final about = [
      'Page ${typing.page + 1}',
      if (line != null && line.font.isNotEmpty) line.font,
      if (line != null && line.size > 0)
        '${line.size.toStringAsFixed(line.size == line.size.roundToDouble() ? 0 : 1)} pt',
    ].join('  ·  ');
    final trouble = typing.trouble, note = typing.note;
    return Row(
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(about, style: context.caption),
              const SizedBox(height: 2),
              Text(
                trouble != null
                    ? 'The page does not show this yet. $trouble'
                    : note ??
                          (typing.para.wraps
                              ? 'Type on the page. The paragraph sets itself again as you go; the rest of the page stays.'
                              : 'Type on the page. This line stands alone, so it grows and shrinks at its end.'),
                key: const ValueKey('typing-note'),
                style: context.caption.copyWith(
                  color: trouble != null ? context.warn : context.text3,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Button(
          key: const ValueKey('typing-undo'),
          onPressed: () => session.endTyping(keep: false),
          child: const Text('Put it back'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: const ValueKey('typing-done'),
          onPressed: () => session.endTyping(),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

/// Tells the person what came of typing on the page.
void _typed(BuildContext context, Typing typed, bool kept) {
  if (!kept || !typed.live) return;
  if (typed.trouble case final trouble?) {
    notify(
      context,
      'Not all of it is on the page',
      message: trouble,
      severity: InfoBarSeverity.warning,
    );
  } else if (typed.note case final note?) {
    notify(context, 'Changed, with one thing to know', message: note);
  }
}

/// How a changed line is fitted, in the person's words.
const _fits = [
  ('auto', 'Decide for me'),
  ('keep', 'Keep where the line ends'),
  ('shift', 'Let the line end move'),
];

/// The picked line's text, to change where it stands.
class _LineEditor extends StatefulWidget {
  final DocSession session;
  final PickedLine picked;
  final DocActions actions;
  const _LineEditor({
    super.key,
    required this.session,
    required this.picked,
    required this.actions,
  });

  @override
  State<_LineEditor> createState() => _LineEditorState();
}

class _LineEditorState extends State<_LineEditor> {
  late final _text = TextEditingController(text: widget.picked.line.text);
  var _fit = 'auto';
  bool _working = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  bool get _changedText => _text.text != widget.picked.line.text;

  Future<void> _apply() async {
    if (!_changedText || _working) return;
    final picked = widget.picked;
    setState(() => _working = true);
    final result = await attempt(
      context,
      () => widget.session.editLine(
        picked.page,
        picked.line.line,
        _text.text,
        fit: _fit,
      ),
    );
    if (!mounted) return;
    setState(() => _working = false);
    if (result == null) return;
    if (result.note case final note?) {
      notify(context, 'Changed, with one thing to know', message: note);
    } else {
      showToast(
        context,
        'Changed text on page ${picked.page + 1}',
        actionLabel: 'Undo',
        onAction: widget.actions.undo,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.picked.line;
    final about = [
      'Page ${widget.picked.page + 1}',
      if (line.font.isNotEmpty) line.font,
      if (line.size > 0)
        '${line.size.toStringAsFixed(line.size == line.size.roundToDouble() ? 0 : 1)} pt',
    ].join('  ·  ');
    if (!line.editable) {
      return Row(
        children: [
          Expanded(
            child: Notice(
              tone: ChipTone.neutral,
              title: const Text('This text cannot be changed'),
              content: Text(
                '${_reason(line.why)} It can still be read, searched and copied.',
              ),
            ),
          ),
          const SizedBox(width: 12),
          Button(
            onPressed: () => widget.session.pick(null),
            child: const Text('Let go'),
          ),
        ],
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): _apply,
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            widget.session.pick(null),
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(about, style: context.caption)),
              Text('How it is fitted', style: context.caption),
              const SizedBox(width: 8),
              ComboBox<String>(
                key: const ValueKey('line-fit'),
                value: _fit,
                items: [
                  for (final (value, label) in _fits)
                    ComboBoxItem(value: value, child: Text(label)),
                ],
                onChanged: (v) => setState(() => _fit = v ?? 'auto'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextBox(
            key: const ValueKey('line-text'),
            controller: _text,
            autofocus: true,
            decoration: fieldBox(context),
            foregroundDecoration: fieldEdge,
            style: context.bodyLarge,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _apply(),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  'The line is changed where it stands; the rest of the page '
                  'stays as it is.',
                  style: context.caption.copyWith(color: context.text3),
                ),
              ),
              HyperlinkButton(
                key: const ValueKey('line-remove'),
                onPressed: _working
                    ? null
                    : () => widget.actions.removePicked(widget.picked),
                child: const Text('Remove the line'),
              ),
              const SizedBox(width: 8),
              Button(
                onPressed: () => widget.session.pick(null),
                child: const Text('Leave it'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey('line-apply'),
                onPressed: _changedText && !_working ? _apply : null,
                child: const Text('Change'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _reason(String? why) => switch (why) {
    'a drawn (Type 3) font' =>
      'It is set in a drawn (Type 3) font, which has shapes but no letters to type with.',
    'vertical writing' =>
      'It is written from top to bottom, which Palimpsest cannot change yet.',
    final w? when w.startsWith('hidden text') =>
      'It is the hidden text layer of a scan: the letters you see are a picture.',
    _ => 'Palimpsest cannot tell what font it is set in.',
  };
}

/// The picked picture or drawing.
class _DrawingPanel extends StatelessWidget {
  final DocSession session;
  final PickedDrawing picked;
  final DocActions actions;
  const _DrawingPanel({
    required this.session,
    required this.picked,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final drawing = picked.drawing;
    final box = drawing.quad.bounds;
    return Row(
      children: [
        Icon(AppIcons.image, size: 18, color: context.text2),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                drawing.isImage
                    ? 'Picture on page ${picked.page + 1}'
                    : 'Drawing on page ${picked.page + 1}',
                style: context.bodyStrong,
              ),
              Text(
                [
                  if (drawing.isImage && drawing.width > 0)
                    '${drawing.width} × ${drawing.height} pixels',
                  '${box.width.toStringAsFixed(0)} × ${box.height.toStringAsFixed(0)} pt on the page',
                  'Drag it to move it',
                ].join('  ·  '),
                style: context.caption,
              ),
            ],
          ),
        ),
        if (drawing.isImage) ...[
          Button(
            key: const ValueKey('drawing-replace'),
            onPressed: () => actions.replacePicture(picked),
            child: iconLabel(AppIcons.swap, 'Replace the picture…'),
          ),
          const SizedBox(width: 8),
        ],
        Button(
          key: const ValueKey('drawing-remove'),
          onPressed: () => actions.removePicked(picked),
          child: iconLabel(AppIcons.delete, 'Remove'),
        ),
        const SizedBox(width: 8),
        Button(
          onPressed: () => session.pick(null),
          child: const Text('Let go'),
        ),
      ],
    );
  }
}

/// A form field, to fill in.
class _FieldEditor extends StatefulWidget {
  final DocSession session;
  final PickedField picked;
  const _FieldEditor({super.key, required this.session, required this.picked});

  @override
  State<_FieldEditor> createState() => _FieldEditorState();
}

class _FieldEditorState extends State<_FieldEditor> {
  late final _text = TextEditingController(text: widget.picked.field.value);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _fill(String value) => attempt(
    context,
    () => widget.session.setField(
      widget.picked.page,
      widget.picked.field.widget,
      value: value,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final field = widget.picked.field;
    final name = field.label.isNotEmpty ? field.label : field.name;
    final listed = field.options.isNotEmpty && !field.typed;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            widget.session.pick(null),
      },
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: InfoLabel(
              label: name.isEmpty ? 'Field' : name,
              child: listed
                  ? ComboBox<String>(
                      key: const ValueKey('field-choice'),
                      isExpanded: true,
                      value: field.options.contains(field.value)
                          ? field.value
                          : null,
                      placeholder: const Text('Choose one'),
                      items: [
                        for (final o in field.options)
                          ComboBoxItem(value: o, child: Text(o)),
                      ],
                      onChanged: (v) {
                        if (v != null) _fill(v);
                      },
                    )
                  : field.secret
                  ? PasswordBox(
                      key: const ValueKey('field-text'),
                      controller: _text,
                      autofocus: true,
                      onSubmitted: _fill,
                    )
                  : TextBox(
                      key: const ValueKey('field-text'),
                      controller: _text,
                      autofocus: true,
                      maxLines: field.multiline ? 4 : 1,
                      minLines: 1,
                      maxLength: field.max > 0 ? field.max : null,
                      decoration: fieldBox(context),
                      foregroundDecoration: fieldEdge,
                      onSubmitted: field.multiline ? null : _fill,
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Button(
            onPressed: () => widget.session.pick(null),
            child: const Text('Leave it'),
          ),
          if (!listed) ...[
            const SizedBox(width: 8),
            FilledButton(
              key: const ValueKey('field-apply'),
              onPressed: () => _fill(_text.text),
              child: const Text('Fill in'),
            ),
          ],
        ],
      ),
    );
  }
}

/// Selected text: how much, and the way to copy it.
class _SelectionBar extends StatelessWidget {
  final DocSession session;
  final PickedText picked;
  final DocActions actions;
  const _SelectionBar({
    required this.session,
    required this.picked,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final words = picked.text
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .length;
    return Row(
      children: [
        Expanded(
          child: Text(
            '${plural(words, 'word')} selected on page ${picked.page + 1}',
            style: context.caption,
          ),
        ),
        Button(
          onPressed: () => session.pick(null),
          child: const Text('Let go'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: const ValueKey('selection-copy'),
          onPressed: actions.copy,
          child: iconLabel(AppIcons.copy, 'Copy'),
        ),
      ],
    );
  }
}
