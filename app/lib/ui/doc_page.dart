import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import '../agent/doing.dart';
import '../findings.dart';
import '../session.dart';
import '../view_state.dart';
import 'comments.dart';
import 'dialogs.dart';
import 'findings.dart';
import 'keys.dart';
import 'page_images.dart';
import 'page_sheet.dart' show runOnItems;
import 'review.dart';
import 'theme.dart';
import 'typing_field.dart' show textSizes;
import 'viewer.dart';
import 'widgets/common.dart';

/// What the window can do with the open file, for the bars and panels that
/// offer it. The shell owns each, so a button and its shortcut do the same.
class DocActions {
  final Future<void> Function() save,
      saveCopy,
      saveProtected,
      close,
      undo,
      redo;
  final Future<void> Function() insertPicture, insertSignature;
  final VoidCallback facts, ownerPassword, copy;
  final Future<void> Function(Picked picked) removePicked;
  final Future<void> Function(PickedDrawing picked) replacePicture;
  final Future<void> Function(PickedDrawing picked) savePicture;
  final ValueChanged<String> openAddress;

  /// Asks where what is selected or picked is to lead; where a link lies over
  /// it already, or [at] names one, that one is changed.
  final Future<void> Function({(int, PageLink)? at}) link;
  final ValueChanged<Suggestion> showSuggestion;

  /// Copies what an assistant took out of the file, or asks where to save it.
  final Future<void> Function(Finding finding) copyFinding, saveFinding;

  /// Marks the words in hand, or those the next drags go over: highlight,
  /// underline or strike. With write, to say something about them.
  final Future<void> Function(String kind, {bool write}) mark;

  /// A note, where the next click is.
  final VoidCallback note;

  /// Bookmarks the page in view, or takes its bookmark away.
  final VoidCallback bookmark;

  /// Bookmarks a place, called by the words there.
  final Future<void> Function(int page, double y, {String words}) bookmarkPlace;

  /// Asks for the name of an entry of the contents, and puts it there: for
  /// the place given, or the words selected, or the place in view.
  final Future<void> Function({(int, double)? at}) addEntry;
  const DocActions({
    required this.save,
    required this.saveCopy,
    required this.saveProtected,
    required this.close,
    required this.undo,
    required this.redo,
    required this.insertPicture,
    required this.insertSignature,
    required this.facts,
    required this.ownerPassword,
    required this.copy,
    required this.removePicked,
    required this.replacePicture,
    required this.savePicture,
    required this.openAddress,
    required this.link,
    required this.showSuggestion,
    required this.copyFinding,
    required this.saveFinding,
    required this.mark,
    required this.note,
    required this.bookmark,
    required this.bookmarkPlace,
    required this.addEntry,
  });
}

/// The open file: its tool bar, the pages, and under them what can be done
/// with whatever is picked.
class DocPage extends StatelessWidget {
  final DocSession session;
  final PageImages images;
  final ViewState view;
  final DocActions actions;

  /// Changes whether the pages are on dark paper; null in the light theme.
  final VoidCallback? onPaper;

  /// What the assistant is on now, shown on the pages it is about.
  final ValueListenable<AgentDoing?>? doing;
  const DocPage({
    super.key,
    required this.session,
    required this.images,
    required this.view,
    required this.actions,
    this.onPaper,
    this.doing,
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([session, view]),
    builder: (context, _) {
      final bar = _Bar(
        session: session,
        view: view,
        actions: actions,
        dark: !session.locked && images.dark,
        onPaper: session.locked ? null : onPaper,
      );
      if (session.locked) {
        return PaperFrame(
          bar: bar,
          child: SafeArea(child: _Locked(session: session)),
        );
      }
      final info = session.info;
      final finding = session.findings
          .where((f) => f.id == view.finding)
          .firstOrNull;
      void typed(Typing t, bool kept) => _typed(context, t, kept);
      final under = [
        if (view.findOpen) _FindBar(session: session, view: view),
        if (session.tool != Tool.read && !info.mayChange)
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
      ];
      final work = SplitWithPanel(
        initial: 420,
        min: 280,
        panel: finding == null
            ? null
            : FindingPanel(
                key: ValueKey('panel-${finding.id}'),
                session: session,
                view: view,
                finding: finding,
                actions: actions,
              ),
        child: DocViewer(
          doing: doing,
          reviewing: view.review,
          session: session,
          images: images,
          view: view,
          onAddress: actions.openAddress,
          actions: actions,
          onSavePicture: actions.savePicture,
          onLink: (page, link) => unawaited(actions.link(at: (page, link))),
          onAddLink: () => unawaited(actions.link()),
          onSuggestion: actions.showSuggestion,
          onTyped: typed,
          onUndo: actions.undo,
          onRedo: actions.redo,
        ),
      );
      final foot = [
        if (session.picked == null &&
            session.typing == null &&
            session.placing == null)
          ReviewBar(session: session, view: view),
        _PickedPanel(session: session, actions: actions, onTyped: typed),
      ];
      // On paper they are bands across the page, on glass as wide as their
      // words need.
      Widget? band(List<Widget> parts) => parts.isEmpty
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: context.glass.floats
                  ? CrossAxisAlignment.center
                  : CrossAxisAlignment.stretch,
              children: parts,
            );
      return PaperFrame(
        bar: bar,
        under: band(under),
        foot: band(foot),
        child: work,
      );
    },
  );
}

/// Runs what a menu item opens once the menu itself has closed, so that a
/// dialog is not opened under it.
void afterMenu(Future<void> Function() action) =>
    unawaited(Future<void>.delayed(Duration.zero, action));

/// What a button does, with its key as this computer writes it.
String _hint(String words, String key) => '$words (${keyName(key)})';

/// The bar over the pages: the tool in hand, undo and redo, how large the
/// pages are, and what to do with the file.
class _Bar extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  final DocActions actions;

  /// Whether the pages are on dark paper, and what changes that; there is
  /// nothing to change in the light theme.
  final bool dark;
  final VoidCallback? onPaper;
  const _Bar({
    required this.session,
    required this.view,
    required this.actions,
    this.dark = false,
    this.onPaper,
  });

  @override
  Widget build(BuildContext context) {
    if (context.glass.floats) {
      return LayoutBuilder(
        builder: (context, room) => _panes(context, room.maxWidth),
      );
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
      decoration: BoxDecoration(
        color: context.pageFill,
        border: Border(bottom: BorderSide(color: context.divider)),
      ),
      child: LayoutBuilder(
        builder: (context, room) => _row(context, room.maxWidth),
      ),
    );
  }

  /// The bar in [all] the room there is: in a narrow window icons do without
  /// their names, and then the wheel, the keys and the search are left to do
  /// what has no button, least needed first.
  Widget _row(BuildContext context, double all) {
    final locked = session.locked;
    // The button for the sidebar stands here while that is hidden.
    final room = view.sidebarOpen ? all : all - 40;
    final named = room > 960, sizes = room > (onPaper == null ? 760 : 800);
    return Row(
      children: [
        if (!view.sidebarOpen) ...[
          SidebarToggle(onPressed: () => view.sidebarOpen = true),
          const SizedBox(width: 4),
        ],
        _tool(),
        const SizedBox(width: 8),
        if (!locked) ...[
          _add(named),
          const SizedBox(width: 4),
          _comment(named),
          const SizedBox(width: 8),
        ],
        if (room > 540) ...[_undo(), _redo(), const SizedBox(width: 8)],
        if (!locked) ...[
          if (sizes) _smaller(),
          if (room > 660) _size(),
          if (sizes) _larger(),
          if (onPaper != null && sizes) _paper(),
        ],
        Expanded(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: sizes ? 12 : 4),
            child: _name(context),
          ),
        ),
        _busy(),
        if (!locked) ...[
          if (room > 600) _bookmark(context),
          _find(),
          const SizedBox(width: 4),
          _file(),
          const SizedBox(width: 8),
          _save(sizes),
        ],
      ],
    );
  }

  /// The same controls where they float over the pages: on a pane together
  /// what is used together, and the name of the file on the desk between
  /// them.
  Widget _panes(BuildContext context, double all) {
    final locked = session.locked;
    // The button for the sidebar has a pane of its own while that is hidden.
    final room = view.sidebarOpen ? all : all - 48;
    // What there is no room for is left to the keys and the search, least
    // needed first.
    final named = room > 1040, words = room > 900, sizes = room > 810;
    final steps = room > 650, marks = room > 560;
    return PaperBar(
      items: [
        if (!view.sidebarOpen)
          BarItem.buttons([
            SidebarToggle(onPressed: () => view.sidebarOpen = true),
          ]),
        BarItem(_tool()),
        if (!locked) BarItem.buttons([_add(named), _comment(named)]),
        if (steps) BarItem.buttons([_undo(), _redo()]),
        BarItem.words(
          LayoutBuilder(
            builder: (context, cell) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: _name(context)),
                if (cell.maxWidth > 160) ...[
                  const SizedBox(width: 10),
                  _busy(),
                ],
              ],
            ),
          ),
        ),
        if (!locked) ...[
          if (sizes)
            BarItem.buttons([
              _smaller(),
              _size(),
              _larger(),
              if (onPaper != null) _paper(),
            ]),
          if (marks) BarItem.buttons([_bookmark(context), _find()]),
          BarItem.buttons([_file()]),
          BarItem(
            _saveOnGlass(context, words),
            tint: session.changed ? context.accent : null,
          ),
        ],
      ],
    );
  }

  Widget _tool() => SizedBox(
    width: 156,
    child: Segmented<Tool>(
      keyPrefix: 'tool',
      items: const [(Tool.read, 'Read'), (Tool.edit, 'Edit')],
      selected: session.tool,
      onChanged: session.locked ? null : (tool) => session.tool = tool,
    ),
  );

  Widget _add(bool named) => MenuButton(
    key: const ValueKey('bar-insert'),
    disabled: !session.info.mayChange,
    title: named
        ? iconLabel(AppIcons.add, 'Add')
        : const Icon(AppIcons.add, size: 16, semanticLabel: 'Add'),
    items: [
      MenuFlyoutItem(
        key: const ValueKey('insert-text'),
        leading: const Icon(AppIcons.text, size: 16),
        text: const Text('Text'),
        onPressed: () => session.placing = const PlacingText(),
      ),
      MenuFlyoutItem(
        key: const ValueKey('insert-picture'),
        leading: const Icon(AppIcons.image, size: 16),
        text: const Text('Picture…'),
        onPressed: () => afterMenu(actions.insertPicture),
      ),
      MenuFlyoutItem(
        key: const ValueKey('insert-signature'),
        leading: const Icon(AppIcons.signature, size: 16),
        text: const Text('Signature…'),
        onPressed: () => afterMenu(actions.insertSignature),
      ),
    ],
  );

  Widget _comment(bool named) => MenuButton(
    key: const ValueKey('bar-comment'),
    disabled: !session.info.mayComment,
    title: named
        ? iconLabel(AppIcons.comment, 'Comment')
        : const Icon(AppIcons.comment, size: 16, semanticLabel: 'Comment'),
    items: [
      MenuFlyoutItem(
        key: const ValueKey('comment-highlight'),
        leading: const Icon(AppIcons.highlight, size: 16),
        text: const Text('Highlight'),
        onPressed: () => unawaited(actions.mark('highlight')),
      ),
      MenuFlyoutItem(
        key: const ValueKey('comment-underline'),
        leading: const Icon(AppIcons.underline, size: 16),
        text: const Text('Underline'),
        onPressed: () => unawaited(actions.mark('underline')),
      ),
      MenuFlyoutItem(
        key: const ValueKey('comment-strike'),
        leading: const Icon(AppIcons.strike, size: 16),
        text: const Text('Strike out'),
        onPressed: () => unawaited(actions.mark('strike')),
      ),
      const MenuFlyoutSeparator(),
      MenuFlyoutItem(
        key: const ValueKey('comment-note'),
        leading: const Icon(AppIcons.note, size: 16),
        text: const Text('Note'),
        onPressed: actions.note,
      ),
    ],
  );

  Widget _undo() {
    final last = session.lastStep;
    return Tooltip(
      message: last == null
          ? 'Nothing to undo'
          : _hint('Undo: ${last.words}', 'Ctrl Z'),
      child: IconButton(
        key: const ValueKey('bar-undo'),
        icon: const Icon(AppIcons.undo, size: 16),
        onPressed: session.canUndo ? actions.undo : null,
      ),
    );
  }

  Widget _redo() {
    final next = session.nextStep;
    return Tooltip(
      message: next == null
          ? 'Nothing to put back'
          : _hint('Put back: ${next.words}', redoKeys),
      child: IconButton(
        key: const ValueKey('bar-redo'),
        icon: const Icon(AppIcons.redo, size: 16),
        onPressed: session.canRedo ? actions.redo : null,
      ),
    );
  }

  Widget _smaller() => Tooltip(
    message: _hint('Smaller', 'Ctrl −'),
    child: IconButton(
      icon: const Icon(AppIcons.zoom_out, size: 16),
      onPressed: () => view.zoomTo(view.shownZoom.value / 1.2),
    ),
  );

  Widget _size() => ValueListenableBuilder<double>(
    valueListenable: view.shownZoom,
    builder: (context, zoom, _) => Tooltip(
      message: view.fitWidth
          ? 'The page fills the width of the window'
          : _hint('Fit the page to the width of the window', 'Ctrl 0'),
      child: HyperlinkButton(
        key: const ValueKey('bar-zoom'),
        onPressed: view.fit,
        child: Text('${(zoom * 100).round()}%', style: context.caption),
      ),
    ),
  );

  Widget _larger() => Tooltip(
    message: _hint('Larger', 'Ctrl +'),
    child: IconButton(
      icon: const Icon(AppIcons.zoom_in, size: 16),
      onPressed: () => view.zoomTo(view.shownZoom.value * 1.2),
    ),
  );

  Widget _paper() => Tooltip(
    message: dark
        ? _hint('Show the pages in their own colours', 'Ctrl Shift L')
        : _hint('Show the pages on dark paper', 'Ctrl Shift L'),
    child: IconButton(
      key: const ValueKey('bar-paper'),
      icon: Icon(dark ? AppIcons.sun : AppIcons.moon, size: 16),
      onPressed: onPaper,
    ),
  );

  Widget _name(BuildContext context) {
    final locked = session.locked;
    return Text(
      locked
          ? session.name
          : '${session.name}  ·  page ${session.page + 1} of ${session.pageCount}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.center,
      style: context.caption,
    );
  }

  Widget _busy() => ValueListenableBuilder<String?>(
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
  );

  Widget _bookmark(BuildContext context) => Tooltip(
    message: session.pageMark(session.page) == null
        ? _hint('Bookmark this page', 'Ctrl D')
        : _hint('Take the bookmark off this page', 'Ctrl D'),
    child: IconButton(
      key: const ValueKey('bar-bookmark'),
      icon: Icon(
        AppIcons.bookmark,
        size: 16,
        color: session.pageMark(session.page) == null ? null : context.accent,
      ),
      onPressed: actions.bookmark,
    ),
  );

  Widget _find() => Tooltip(
    message: _hint('Find words in the file', 'Ctrl F'),
    child: IconButton(
      key: const ValueKey('bar-find'),
      icon: const Icon(AppIcons.search, size: 16),
      onPressed: view.find,
    ),
  );

  Widget _file() => MenuButton(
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
  );

  Widget _save(bool named) => Tooltip(
    message: _saveSays,
    child: FilledButton(
      key: const ValueKey('bar-save'),
      onPressed: session.changed ? actions.save : null,
      child: named
          ? iconLabel(AppIcons.save, 'Save')
          : const Icon(AppIcons.save, size: 16, semanticLabel: 'Save'),
    ),
  );

  /// The pane is the button's own colour, so the button is only its words.
  Widget _saveOnGlass(BuildContext context, bool named) => Tooltip(
    message: _saveSays,
    child: Button(
      key: const ValueKey('bar-save'),
      style: ButtonStyle(
        foregroundColor: session.changed
            ? WidgetStatePropertyAll(context.onAccent)
            : null,
      ),
      onPressed: session.changed ? actions.save : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: named
            ? iconLabel(AppIcons.save, 'Save')
            : const Icon(AppIcons.save, size: 16, semanticLabel: 'Save'),
      ),
    ),
  );

  String get _saveSays => session.changed
      ? _hint('Save the changes to ${session.name}', 'Ctrl S')
      : 'Nothing has changed since the file was saved';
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
  late String _query = widget.session.query;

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

  /// Enter goes to the next place, or with Shift to the one before; what was
  /// typed since is looked for first.
  void _enter() {
    final session = widget.session;
    final back = HardwareKeyboard.instance.isShiftPressed;
    _typing?.cancel();
    if (_text.text.trim() == session.query && session.hits.isNotEmpty) {
      session.nextHit(back ? -1 : 1);
    } else {
      _search();
    }
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    if (_query != session.query) {
      // Words that are not typed here: a Mac's ⌘E looks for what is selected.
      _query = session.query;
      if (_query != _text.text.trim() && !(_typing?.isActive ?? false)) {
        final words = _query;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _text.text = words;
        });
      }
    }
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
    final floats = context.glass.floats;
    final Widget bar = Container(
      padding: floats
          ? const EdgeInsets.fromLTRB(8, 6, 6, 6)
          : const EdgeInsets.fromLTRB(12, 6, 12, 6),
      decoration: floats
          ? null
          : BoxDecoration(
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
                  onSubmitted: (_) => _enter(),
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
              message: _hint('The one before', 'Shift $nextKeys'),
              child: IconButton(
                icon: const Icon(AppIcons.up, size: 14),
                onPressed: hits == 0 ? null : () => session.nextHit(-1),
              ),
            ),
            Tooltip(
              message: _hint('The next one', nextKeys),
              child: IconButton(
                icon: const Icon(AppIcons.down, size: 14),
                onPressed: hits == 0 ? null : session.nextHit,
              ),
            ),
            if (!floats) const Spacer(),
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
    if (!floats) return bar;
    // Under the button that opened it.
    return Align(
      alignment: Alignment.topRight,
      heightFactor: 1,
      child: SizedBox(width: 480, child: GlassPane(radius: 14, child: bar)),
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
  final _keys = FocusNode();
  String? _problem;
  bool _working = false;

  @override
  void initState() {
    super.initState();
    giveKeys(_keys);
  }

  @override
  void dispose() {
    // The password box ends the focus it is given, by itself (fluent_ui
    // 4.17).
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
              focusNode: _keys,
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
  final void Function(Typing typed, bool kept) onTyped;
  const _PickedPanel({
    required this.session,
    required this.actions,
    required this.onTyped,
  });

  @override
  Widget build(BuildContext context) {
    final picked = session.picked;
    final typing = session.typing;
    final placing = session.placing;
    if (picked == null && typing == null && placing == null) {
      return const SizedBox.shrink();
    }
    final floats = context.glass.floats;
    return PaperFoot(
      child: Container(
        key: const ValueKey('picked-panel'),
        padding: floats
            ? const EdgeInsets.fromLTRB(18, 12, 12, 12)
            : const EdgeInsets.fromLTRB(16, 12, 16, 14),
        decoration: floats
            ? null
            : BoxDecoration(
                color: context.card,
                border: Border(top: BorderSide(color: context.stroke)),
                boxShadow: const [
                  BoxShadow(
                    color: liftShadow,
                    blurRadius: 4,
                    offset: Offset(0, -1),
                  ),
                ],
              ),
        child: switch (picked) {
          null when placing != null => _PlacingBar(
            session: session,
            placing: placing,
          ),
          null => _TypingBar(
            session: session,
            typing: typing!,
            actions: actions,
            onTyped: onTyped,
          ),
          PickedBlock() => _BlockPanel(
            session: session,
            picked: picked,
            actions: actions,
          ),
          PickedLine() => _LineEditor(
            // A line that changed under it is a new line to edit.
            key: ValueKey(
              'line-${picked.page}-${picked.line.line}-${picked.line.text}',
            ),
            session: session,
            picked: picked,
            actions: actions,
          ),
          PickedSeveral() => _SeveralPanel(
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
          PickedComment() => CommentPanel(
            key: ValueKey('comment-${picked.page}-${picked.comment.comment}'),
            session: session,
            picked: picked,
            onUndo: actions.undo,
          ),
          PickedText() => _SelectionBar(
            session: session,
            picked: picked,
            actions: actions,
          ),
        },
      ),
    );
  }
}

/// Shown while something waits for the click that puts it on a page.
class _PlacingBar extends StatelessWidget {
  final DocSession session;
  final Placing placing;
  const _PlacingBar({required this.session, required this.placing});

  @override
  Widget build(BuildContext context) {
    final (icon, title, how) = switch (placing) {
      PlacingText(:final words) when words.isNotEmpty => (
        AppIcons.text,
        'What was copied',
        'Click on a page where it should start. Drag across instead to give it a width: its words then stay inside it.',
      ),
      PlacingText() => (
        AppIcons.text,
        'New text',
        'Click on a page where it should start, then type. Drag across instead to give it a width: its words then stay inside it.',
      ),
      PlacingAim() => (
        AppIcons.link,
        'Where the link leads',
        'Go to the page it should lead to and click on the line there.',
      ),
      PlacingBlock() => (
        AppIcons.run_on,
        'Where the text continues',
        'Click the block it should run on in, also on a page after this one. Or drag out a new block where the page is empty: it takes the last lines.',
      ),
      PlacingMark(kind: 'underline') => (
        AppIcons.underline,
        'Underline',
        'Drag over the words to underline. Each drag marks some, until you are done.',
      ),
      PlacingMark(kind: 'strike') => (
        AppIcons.strike,
        'Strike out',
        'Drag over the words to strike out. Each drag marks some, until you are done.',
      ),
      PlacingMark() => (
        AppIcons.highlight,
        'Highlight',
        'Drag over the words to highlight. Each drag marks some, until you are done.',
      ),
      PlacingNote() => (
        AppIcons.note,
        'A note',
        'Click on a page where it should be, then write what it says.',
      ),
      PlacingPicture(signature: true) => (
        AppIcons.signature,
        'Your signature',
        'Click on a page where its top left corner should be. You can drag it and size it afterwards.',
      ),
      PlacingPicture() => (
        AppIcons.image,
        'A picture',
        'Click on a page where its top left corner should be. You can drag it and size it afterwards.',
      ),
    };
    return Row(
      key: const ValueKey('placing-bar'),
      children: [
        Icon(icon, size: 18, color: context.text2),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: context.bodyStrong),
              Text(how, style: context.caption),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Button(
          key: const ValueKey('placing-cancel'),
          onPressed: () => session.placing = null,
          child: Text(placing is PlacingMark ? 'Done' : 'Leave it'),
        ),
      ],
    );
  }
}

/// "Links to page 4", or to the address.
String _leadsTo(PageLink link) => link.page == null
    ? 'Links to ${link.uri}'
    : 'Links to page ${link.page! + 1}';

/// Links what is picked, or changes the link that lies over it.
class _LinkButton extends StatelessWidget {
  final DocSession session;
  final Picked picked;
  final DocActions actions;
  final bool tight;
  const _LinkButton({
    required this.session,
    required this.picked,
    required this.actions,
    this.tight = false,
  });

  @override
  Widget build(BuildContext context) {
    final link = session.linkOver(DocSession.placesOf(picked))?.$2;
    return Tooltip(
      message: link == null
          ? 'Let it lead to an address or a place in this file'
          : _leadsTo(link),
      child: Button(
        key: const ValueKey('picked-link'),
        onPressed: session.info.mayChange ? () => actions.link() : null,
        child: tight
            ? const Icon(AppIcons.link, size: 16)
            : iconLabel(AppIcons.link, link == null ? 'Link…' : 'Linked'),
      ),
    );
  }
}

String _points(double size) =>
    size.toStringAsFixed(size == size.roundToDouble() ? 0 : 1);

/// "Page 2", or "Pages 2 and 3" for a paragraph that goes on there.
String _pagesOf(Typing typing) {
  final pages = typing.para.pages;
  final first = (pages.firstOrNull ?? typing.page) + 1;
  final last = (pages.lastOrNull ?? typing.page) + 1;
  return first == last
      ? 'Page $first'
      : 'Pages $first ${last == first + 1 ? 'and' : 'to'} $last';
}

/// Shown under the pages while text is typed on one: what it is set in and
/// the way to set it otherwise, where the paragraph ends and the next
/// begins, anything the person should know, and the two ways out.
class _TypingBar extends StatefulWidget {
  final DocSession session;
  final Typing typing;
  final DocActions actions;
  final void Function(Typing typed, bool kept) onTyped;
  const _TypingBar({
    required this.session,
    required this.typing,
    required this.actions,
    required this.onTyped,
  });

  @override
  State<_TypingBar> createState() => _TypingBarState();
}

class _TypingBarState extends State<_TypingBar> {
  List<String> _families = DocSession.familiesNow;
  bool _working = false;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.session.fontFamilies().then((families) {
        if (mounted) setState(() => _families = families);
      }, onError: (_) {}),
    );
  }

  Future<void> _set({String? font, double? size, bool? bold, bool? italic}) =>
      _change(
        () => widget.session.restyle(
          font: font,
          size: size,
          bold: bold,
          italic: italic,
        ),
      );

  /// One change to the paragraph; the controls wait for it.
  Future<void> _change(Future<void> Function() change) async {
    if (_working) return;
    setState(() => _working = true);
    await attempt(context, change);
    if (mounted) setState(() => _working = false);
  }

  Future<void> _end({required bool keep}) async {
    final t = await attempt(
      context,
      () => widget.session.endTyping(keep: keep),
    );
    if (t != null) widget.onTyped(t, keep);
  }

  // What is selected changes without the session telling of it.
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.session.caretMoves,
    builder: (context, _) => _bar(context),
  );

  Widget _bar(BuildContext context) {
    final session = widget.session, typing = widget.typing;
    final para = typing.para;
    final line = para.lines.isEmpty
        ? null
        : session.lineNow(para.pages.first, para.lines.first);
    final fresh = typing.fresh;
    // Of what is selected, or of all of it.
    final style = session.typedStyle;
    final name = style.font ?? (fresh == null ? 'Several fonts' : '');
    final size = style.size ?? 0;
    final bold = style.bold ?? false, italic = style.italic ?? false;
    final others = typing.others.toList()..sort();
    final link = session.typedLink?.$2;
    final selected = typing.from != typing.to;
    final trouble = typing.trouble, note = typing.note;
    final can = !_working && session.info.mayChange;
    final said = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          [
            _pagesOf(typing),
            if (fresh != null) 'New text',
            if (line != null && line.font.isNotEmpty && style.font != null)
              name,
            if (link != null) _leadsTo(link),
            if (others.isNotEmpty)
              others.length == 1
                  ? 'Page ${others.single + 1} changed too'
                  : '${others.length} other pages changed too (${others.first + 1} to ${others.last + 1})',
          ].join('  ·  '),
          style: context.caption,
        ),
        const SizedBox(height: 2),
        Text(
          trouble != null
              ? 'The page does not show all of this yet. $trouble'
              : typing.hint ??
                    (typing.breaks
                        ? 'What you type now starts a new paragraph under this one. Backspace goes back to this one.'
                        : null) ??
                    note ??
                    (fresh != null
                        ? 'Type on the page. The font and the size here are for all of it.'
                        : typing.shapes
                        ? 'Type on the page: the paragraph sets itself again as you go. Enter splits it, and the handles of its frame size it.'
                        : para.wraps
                        ? 'Type on the page: the paragraph sets itself again as you go.'
                        : 'Type on the page. This line stands alone, so it grows and shrinks at its end.'),
          key: const ValueKey('typing-note'),
          style: context.caption.copyWith(
            color: trouble != null || typing.hint != null
                ? context.warn
                : context.text3,
          ),
        ),
      ],
    );
    // The keys may go to these for a moment: the typing waits.
    final controls = Listener(
      onPointerDown: (_) => typing.held = true,
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Tooltip(
            message: fresh != null || !selected
                ? 'The font, for all of this text'
                : 'The font, for what is selected',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 176,
                  child: ComboBox<String>(
                    key: const ValueKey('typing-font'),
                    isExpanded: true,
                    value: _families.contains(fresh?.font) ? fresh?.font : null,
                    placeholder: Text(
                      name.isEmpty ? 'Font' : name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    items: [
                      for (final family in _families)
                        ComboBoxItem(value: family, child: Text(family)),
                    ],
                    onChanged: can && _families.isNotEmpty
                        ? (family) {
                            if (family != null) unawaited(_set(font: family));
                          }
                        : null,
                    onClose: session.takeKeys,
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 100,
                  child: ComboBox<double>(
                    key: const ValueKey('typing-size'),
                    isExpanded: true,
                    value: textSizes.contains(size) ? size : null,
                    placeholder: Text(
                      size > 0 ? '${_points(size)} pt' : 'Several',
                      maxLines: 1,
                      softWrap: false,
                    ),
                    items: [
                      for (final s in textSizes)
                        ComboBoxItem(value: s, child: Text('${_points(s)} pt')),
                    ],
                    onChanged: can
                        ? (s) {
                            if (s != null) unawaited(_set(size: s));
                          }
                        : null,
                    onClose: session.takeKeys,
                  ),
                ),
                const SizedBox(width: 6),
                Tooltip(
                  message: _hint(bold ? 'Not bold' : 'Bold', 'Ctrl B'),
                  child: ToggleButton(
                    key: const ValueKey('typing-bold'),
                    checked: bold,
                    onChanged: can
                        ? (on) {
                            unawaited(_set(bold: on));
                            session.takeKeys();
                          }
                        : null,
                    child: const Icon(AppIcons.bold, size: 14),
                  ),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: _hint(italic ? 'Upright' : 'Italic', 'Ctrl I'),
                  child: ToggleButton(
                    key: const ValueKey('typing-italic'),
                    checked: italic,
                    onChanged: can
                        ? (on) {
                            unawaited(_set(italic: on));
                            session.takeKeys();
                          }
                        : null,
                    child: const Icon(AppIcons.italic, size: 14),
                  ),
                ),
              ],
            ),
          ),
          if (fresh == null)
            Tooltip(
              message: link != null
                  ? _hint('Change or remove this link', 'Ctrl K')
                  : selected
                  ? _hint('Link what is selected', 'Ctrl K')
                  : 'Select the words to link first',
              child: ToggleButton(
                key: const ValueKey('typing-link'),
                checked: link != null,
                onChanged: can && (selected || link != null)
                    ? (_) => unawaited(widget.actions.link())
                    : null,
                child: const Icon(AppIcons.link, size: 14),
              ),
            ),
          if (fresh == null)
            Tooltip(
              message:
                  typing.start.fixed ??
                  'Make two paragraphs of it, or one with the next',
              child: MenuButton(
                key: const ValueKey('typing-paragraph'),
                title: iconLabel(AppIcons.paragraph, 'Paragraph'),
                placement: FlyoutPlacementMode.topCenter,
                disabled: !can || !typing.shapes,
                onClose: session.takeKeys,
                items: [
                  MenuFlyoutItem(
                    key: const ValueKey('paragraph-split'),
                    leading: const Icon(AppIcons.split, size: 16),
                    text: const Text('Split at the cursor (Enter)'),
                    onPressed: () => _change(
                      () => session.splitTyping(widget.typing.extent),
                    ),
                  ),
                  MenuFlyoutItem(
                    key: const ValueKey('paragraph-join-before'),
                    leading: const Icon(AppIcons.join, size: 16),
                    text: const Text('Join with the one before'),
                    onPressed: () =>
                        _change(() => session.joinTyping(next: false)),
                  ),
                  MenuFlyoutItem(
                    key: const ValueKey('paragraph-join-after'),
                    leading: const Icon(AppIcons.join, size: 16),
                    text: const Text('Join with the one after'),
                    onPressed: () =>
                        _change(() => session.joinTyping(next: true)),
                  ),
                  if (session.pageCount > 1) ...[
                    const MenuFlyoutSeparator(),
                    ToggleMenuFlyoutItem(
                      text: const Text('Text runs on to the next page'),
                      value: session.runsOn,
                      onChanged: (on) => _change(() => session.setRunsOn(on)),
                    ),
                  ],
                ],
              ),
            ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: 'Take back what was typed (Esc)',
                child: Button(
                  key: const ValueKey('typing-undo'),
                  onPressed: () => _end(keep: false),
                  child: const Text('Put it back'),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: _hint('Keep what was typed', 'Ctrl Enter'),
                child: FilledButton(
                  key: const ValueKey('typing-done'),
                  onPressed: () => _end(keep: true),
                  child: const Text('Done'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, room) => room.maxWidth < 960
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [said, const SizedBox(height: 8), controls],
            )
          : Row(
              children: [
                Expanded(child: said),
                const SizedBox(width: 12),
                controls,
              ],
            ),
    );
  }
}

/// What is picked, and what can be done with it: words, and buttons after
/// them. In less than [needs] the buttons get a line of their own, so that the
/// words are not pressed into a column.
class _FootRow extends StatelessWidget {
  final IconData? icon;
  final Widget title;
  final Widget? note;
  final double needs;
  final List<Widget> buttons;
  const _FootRow({
    super.key,
    this.icon,
    required this.title,
    this.note,
    required this.needs,
    required this.buttons,
  });

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, room) {
      final words = Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: context.text2),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [title, ?note],
            ),
          ),
          if (room.maxWidth >= needs) ...[
            const SizedBox(width: 12),
            for (final (i, button) in buttons.indexed) ...[
              if (i > 0) const SizedBox(width: 8),
              button,
            ],
          ],
        ],
      );
      if (room.maxWidth >= needs) return words;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          words,
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: buttons,
          ),
        ],
      );
    },
  );
}

/// Several things that are picked together.
class _SeveralPanel extends StatelessWidget {
  final DocSession session;
  final PickedSeveral picked;
  final DocActions actions;
  const _SeveralPanel({
    required this.session,
    required this.picked,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) => _FootRow(
    key: const ValueKey('several-panel'),
    icon: AppIcons.move,
    title: Text(
      '${plural(picked.things, 'thing')} on page ${picked.page + 1}',
      style: context.bodyStrong,
    ),
    note: Text(
      'Drag them to move them together, or use the arrow keys  ·  '
      'Shift and a click picks one more, or lets it go',
      style: context.caption,
    ),
    needs: 520,
    buttons: [
      Button(
        key: const ValueKey('several-remove'),
        onPressed: () => actions.removePicked(picked),
        child: iconLabel(AppIcons.delete, 'Remove'),
      ),
      Button(onPressed: () => session.pick(null), child: const Text('Let go')),
    ],
  );
}

/// The paragraph that is picked as a whole, or a line of it.
class _BlockPanel extends StatelessWidget {
  final DocSession session;
  final PickedBlock picked;
  final DocActions actions;
  const _BlockPanel({
    required this.session,
    required this.picked,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, room) => _row(context, room.maxWidth < 1000),
  );

  /// [tight]: there is no room for words on every button.
  Widget _row(BuildContext context, bool tight) {
    Widget label(IconData icon, String text) =>
        tight ? Icon(icon, size: 16) : iconLabel(icon, text);
    final lines = picked.lines.length;
    final para = picked.para;
    final sized = picked.part >= 0;
    final box = sized ? para!.parts[picked.part].box : picked.box;
    final linked =
        sized &&
        (para!.blockAfter(picked.part) >= 0 ||
            para.blockBefore(picked.part) >= 0);
    // The pages the rest of it stands on.
    final elsewhere = [
      for (final p in {...?para?.pages})
        if (p != picked.page) p + 1,
    ];
    return _FootRow(
      key: const ValueKey('block-panel'),
      icon: AppIcons.move,
      title: Text(
        picked.whole
            ? 'Paragraph on page ${picked.page + 1}'
            : 'Line on page ${picked.page + 1}',
        style: context.bodyStrong,
      ),
      note: Text(
        key: const ValueKey('block-note'),
        [
          if (picked.whole) plural(lines, 'line'),
          if (!picked.narrowed)
            '${box.width.toStringAsFixed(0)} × ${box.height.toStringAsFixed(0)} pt',
          if (picked.whole && elsewhere.isNotEmpty)
            'The rest of it is on page ${elsewhere.join(', ')}',
          if (picked.note case final note?)
            note
          else ...[
            sized
                ? 'Drag it to move it, or a handle of its frame to size it'
                : 'Drag it to move it, or use the arrow keys',
            if (picked.whole) 'Alt and a click picks one line of it',
          ],
        ].join('  ·  '),
        style: context.caption,
      ),
      needs: 560,
      buttons: [
        if (picked.narrowed && picked.slot > 0)
          Tooltip(
            message: 'This line and those after it become a paragraph',
            child: Button(
              key: const ValueKey('block-split'),
              onPressed: para?.fixed == null
                  ? () => attempt(context, session.splitPicked)
                  : null,
              child: iconLabel(AppIcons.split, 'Start a paragraph here'),
            ),
          )
        else
          Tooltip(
            message: para?.fixed ?? 'Make one paragraph of it and the next',
            child: MenuButton(
              key: const ValueKey('block-join'),
              title: label(AppIcons.join, 'Join'),
              placement: FlyoutPlacementMode.topCenter,
              disabled: para == null || para.fixed != null,
              items: [
                MenuFlyoutItem(
                  key: const ValueKey('block-join-before'),
                  text: const Text('With the one before'),
                  onPressed: () =>
                      attempt(context, () => session.joinPicked(next: false)),
                ),
                MenuFlyoutItem(
                  key: const ValueKey('block-join-after'),
                  text: const Text('With the one after'),
                  onPressed: () =>
                      attempt(context, () => session.joinPicked(next: true)),
                ),
              ],
            ),
          ),
        if (!picked.narrowed)
          Tooltip(
            message:
                para?.fixed ??
                'Let the text run on from this block into another one',
            child: MenuButton(
              key: const ValueKey('block-run-on'),
              title: label(AppIcons.run_on, linked ? 'Continues' : 'Continue'),
              placement: FlyoutPlacementMode.topCenter,
              disabled: !sized || para?.fixed != null,
              items: runOnItems(context, session, picked),
            ),
          ),
        _LinkButton(
          session: session,
          picked: picked,
          actions: actions,
          tight: tight,
        ),
        Tooltip(
          message: picked.whole && elsewhere.isNotEmpty
              ? 'Only what stands on this page'
              : 'Take it off the page',
          child: Button(
            key: const ValueKey('block-remove'),
            onPressed: () => actions.removePicked(picked),
            child: label(AppIcons.delete, 'Remove'),
          ),
        ),
        Button(
          onPressed: () => session.pick(null),
          child: const Text('Let go'),
        ),
      ],
    );
  }
}

/// Tells the person what came of typing on the page.
void _typed(BuildContext context, Typing typed, bool kept) {
  if (!kept) return;
  if (typed.trouble case final trouble?) {
    notify(
      context,
      'Not all of it is on the page',
      message: trouble,
      severity: InfoBarSeverity.warning,
    );
  } else if (typed.note case final note? when typed.live) {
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
  final _keys = FocusNode();
  var _fit = 'auto';
  bool _working = false;

  @override
  void initState() {
    super.initState();
    giveKeys(_keys);
  }

  @override
  void dispose() {
    _keys.dispose();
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
        AppKeys.command(LogicalKeyboardKey.enter): _apply,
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
            focusNode: _keys,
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
    return _FootRow(
      icon: AppIcons.image,
      title: Text(
        drawing.isImage
            ? 'Picture on page ${picked.page + 1}'
            : 'Drawing on page ${picked.page + 1}',
        style: context.bodyStrong,
      ),
      note: Text(
        [
          if (drawing.isImage && drawing.width > 0)
            '${drawing.width} × ${drawing.height} pixels',
          '${box.width.toStringAsFixed(0)} × ${box.height.toStringAsFixed(0)} pt on the page',
          'Drag it to move it, or a corner to size it',
        ].join('  ·  '),
        style: context.caption,
      ),
      needs: drawing.isImage ? 920 : 620,
      buttons: [
        if (drawing.isImage) ...[
          Tooltip(
            message: 'Its own pixels, as the file holds them',
            child: Button(
              key: const ValueKey('drawing-save'),
              onPressed: () => actions.savePicture(picked),
              child: iconLabel(AppIcons.save_copy, 'Save as…'),
            ),
          ),
          Button(
            key: const ValueKey('drawing-replace'),
            onPressed: () => actions.replacePicture(picked),
            child: iconLabel(AppIcons.swap, 'Replace the picture…'),
          ),
        ],
        _LinkButton(session: session, picked: picked, actions: actions),
        Button(
          key: const ValueKey('drawing-remove'),
          onPressed: () => actions.removePicked(picked),
          child: iconLabel(AppIcons.delete, 'Remove'),
        ),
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
  final _keys = FocusNode();

  @override
  void initState() {
    super.initState();
    giveKeys(_keys);
  }

  @override
  void dispose() {
    // A password box has done it (see _LockedState).
    if (!widget.picked.field.secret) _keys.dispose();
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

  /// Tab: what was typed is filled in, and the next field has the keys.
  void _next({bool back = false}) => unawaited(
    attempt(
      context,
      () => widget.session.nextField(
        widget.picked,
        back: back,
        value: widget.picked.field.typed || widget.picked.field.type == 'text'
            ? _text.text
            : null,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final field = widget.picked.field;
    final name = field.label.isNotEmpty ? field.label : field.name;
    final ticked = field.type == 'checkbox' || field.type == 'radio';
    final listed = field.options.isNotEmpty && !field.typed && !ticked;
    void tick(bool? on) => unawaited(
      attempt(
        context,
        () => widget.session.setField(
          widget.picked.page,
          field.widget,
          on: field.type == 'radio' || (on ?? false),
        ),
      ),
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            widget.session.pick(null),
        const SingleActivator(LogicalKeyboardKey.tab): _next,
        const SingleActivator(LogicalKeyboardKey.tab, shift: true): () =>
            _next(back: true),
      },
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: InfoLabel(
              label: name.isEmpty ? 'Field' : name,
              child: ticked
                  ? field.type == 'radio'
                        ? RadioGroup<bool>(
                            groupValue: field.on ? true : null,
                            onChanged: tick,
                            child: RadioButton<bool>(
                              key: const ValueKey('field-tick'),
                              value: true,
                              focusNode: _keys,
                              content: const Text('Choose this one'),
                            ),
                          )
                        : Checkbox(
                            key: const ValueKey('field-tick'),
                            focusNode: _keys,
                            checked: field.on,
                            onChanged: tick,
                            content: Text(field.on ? 'Ticked' : 'Not ticked'),
                          )
                  : listed
                  ? ComboBox<String>(
                      key: const ValueKey('field-choice'),
                      focusNode: _keys,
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
                      focusNode: _keys,
                      onSubmitted: _fill,
                    )
                  : TextBox(
                      key: const ValueKey('field-text'),
                      controller: _text,
                      focusNode: _keys,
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
          if (!listed && !ticked) ...[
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
    final pages = picked.after.length + 1;
    final words = picked.text
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .length;
    return _FootRow(
      title: Text(
        pages > 1
            ? '${plural(words, 'word')} selected on $pages pages'
            : '${plural(words, 'word')} selected on page ${picked.page + 1}',
        style: context.caption,
      ),
      needs: session.info.mayComment ? 620 : 420,
      buttons: [
        if (session.info.mayComment) ...[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (kind, name, icon) in const [
                ('highlight', 'Highlight', AppIcons.highlight),
                ('underline', 'Underline', AppIcons.underline),
                ('strike', 'Strike out', AppIcons.strike),
              ])
                Tooltip(
                  message: name,
                  child: IconButton(
                    key: ValueKey('selection-$kind'),
                    icon: Icon(icon, size: 16),
                    onPressed: () => unawaited(actions.mark(kind)),
                  ),
                ),
            ],
          ),
          Button(
            key: const ValueKey('selection-comment'),
            onPressed: () => unawaited(actions.mark('highlight', write: true)),
            child: iconLabel(AppIcons.comment, 'Comment'),
          ),
        ],
        Button(
          onPressed: () => session.pick(null),
          child: const Text('Let go'),
        ),
        FilledButton(
          key: const ValueKey('selection-copy'),
          onPressed: actions.copy,
          child: iconLabel(AppIcons.copy, 'Copy'),
        ),
      ],
    );
  }
}
