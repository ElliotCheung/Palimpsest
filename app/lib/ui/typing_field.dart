import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';

import '../host.dart';
import '../session.dart';
import 'dialogs.dart';
import 'keys.dart';
import 'theme.dart';

/// The sizes offered for text, in points.
const textSizes = <double>[
  6, 7, 8, 9, 10, 10.5, 11, 12, 14, 16, 18, 20, 24, 28, 36, 48, 72, //
];

/// Takes the keys for the paragraph that is typed in ([DocSession.typing]),
/// on whichever pages its words stand. Nothing of it is seen: it holds the
/// text and what is selected of it, the engine sets the paragraph again after
/// each key, and the sheets draw the caret where the engine put the letters.
///
/// Enter splits the paragraph; Backspace at its start and Delete at its end
/// join it with the one there. Ctrl Enter keeps what was typed and is done,
/// Escape puts it back.
///
/// The field is one long line, and the page breaks it into many: what goes by
/// lines (the start and the end of one, the one above) is answered here, by the
/// lines as they are drawn. All else a text field does itself, with the keys of
/// the system.
class TypingField extends StatefulWidget {
  final DocSession session;

  /// How high the letters are where the caret stands, in pixels: an input
  /// method opens beside them.
  final double height;

  /// The typing has ended: what was typed, and whether it was kept.
  final void Function(Typing typed, bool kept)? onTyped;

  /// Undo and Redo were asked for with the keys, with nothing to go back to
  /// or on to in what was typed.
  final VoidCallback? onUndo, onRedo;

  /// Ctrl K: what is selected is to be linked, or the link there changed.
  final VoidCallback? onLink;

  /// A key goes through the pages, and leaves the caret where it is.
  final ValueChanged<Go>? onGo;

  /// Whether the pages are drawn on dark paper.
  final bool dark;

  const TypingField({
    super.key,
    required this.session,
    required this.height,
    this.onTyped,
    this.onUndo,
    this.onRedo,
    this.onLink,
    this.onGo,
    this.dark = false,
  });

  /// The field and the sheets of the pages together: a click on a sheet is
  /// not a click away from the text that is typed.
  static const group = 'typing on the pages';

  @override
  State<TypingField> createState() => _TypingFieldState();
}

class _TypingFieldState extends State<TypingField> {
  DocSession get session => widget.session;

  final _text = TextEditingController();
  final _focus = FocusNode(debugLabel: 'typing on the page');
  final _trail = _Trail();
  Timer? _focusBack;
  bool _ending = false;

  /// The paragraph whose text the field has.
  Typing? _typing;

  /// What an input method is still putting together: shown beside the caret,
  /// and set on the page once it is done.
  String _pending = '';

  // Up and Down keep to the column they began in: how far across the page
  // that is, and where the last of them went.
  double? _column;
  int? _columnAt;

  @override
  void initState() {
    super.initState();
    _listen(session);
    _text.addListener(_textChanged);
    _focus.addListener(_focusChanged);
    _adopt();
  }

  void _listen(DocSession session) {
    session.addListener(_sessionChanged);
    session.caretMoves.addListener(_caretMoved);
  }

  void _unlisten(DocSession session) {
    session.removeListener(_sessionChanged);
    session.caretMoves.removeListener(_caretMoved);
  }

  @override
  void didUpdateWidget(TypingField old) {
    super.didUpdateWidget(old);
    if (old.session != session) {
      _unlisten(old.session);
      _listen(session);
      _adopt();
    }
  }

  @override
  void dispose() {
    _focusBack?.cancel();
    _unlisten(session);
    // The pages go away: what was typed on them is kept.
    if (session.typing != null && !session.disposed) {
      unawaited(session.endTyping().catchError((_) => null));
    }
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _sessionChanged() {
    if (!mounted) return;
    if (!identical(session.typing, _typing)) setState(_adopt);
    _refocus();
  }

  /// Takes up what the session began to type in: a paragraph that was
  /// clicked, new text put on a page, or what came of splitting a paragraph,
  /// joining it, sizing it or setting it in another font.
  void _adopt() {
    final t = _typing = session.typing;
    if (t == null) return;
    // Each paragraph is gone back in by itself: what another one read must
    // not come back into this one.
    _trail.start(TextEditingValue(text: t.original));
    _text.value = TextEditingValue(
      text: t.want,
      selection: TextSelection(baseOffset: t.base, extentOffset: t.extent),
    );
    _trail.add(_text.value);
    if (!t.held && !_focus.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_typing, t) && !t.held) _focus.requestFocus();
      });
    }
  }

  void _textChanged() {
    final t = _typing;
    if (t == null || !identical(t, session.typing)) return;
    final value = _text.value;
    final pending = _composing ? value.composing.textInside(value.text) : '';
    if (pending != _pending) setState(() => _pending = pending);
    // It may still become anything: the page waits for it.
    if (_composing) return;
    if (t.breaks && value.text != t.want) {
      _startNext(t, value);
      return;
    }
    if (value.text != t.want) session.type(value.text);
    final selection = value.selection;
    if (selection.isValid) {
      session.moveCaret(selection.baseOffset, selection.extentOffset);
    }
    _trail.add(value);
  }

  /// The first letters after Enter at the end of a paragraph: they are the
  /// next one. Anything else that was changed calls that off.
  void _startNext(Typing t, TextEditingValue value) {
    final had = t.want;
    session.breakTyping(false);
    final letters = value.text.startsWith(had)
        ? value.text.substring(had.length).trimLeft()
        : '';
    if (letters.isEmpty) {
      if (value.text.startsWith(had)) {
        // Only a space: nothing to start a paragraph with yet.
        _text.value = TextEditingValue(
          text: had,
          selection: TextSelection.collapsed(offset: had.length),
        );
        session.breakTyping(true);
      } else {
        _textChanged();
      }
      return;
    }
    final text = '$had $letters';
    _text.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    unawaited(attempt(context, () => session.splitTyping(had.length + 1)));
  }

  bool get _composing {
    final composing = _text.value.composing;
    return composing.isValid && !composing.isCollapsed;
  }

  /// The caret was moved by a click on a sheet.
  void _caretMoved() {
    final t = _typing;
    if (t == null || !identical(t, session.typing)) return;
    if (_composing) return;
    if (t.breaks && t.extent != t.want.length) session.breakTyping(false);
    final now = _text.selection;
    if (now.baseOffset == t.base && now.extentOffset == t.extent) return;
    final end = _text.text.length;
    _text.selection = TextSelection(
      baseOffset: t.base.clamp(0, end),
      extentOffset: t.extent.clamp(0, end),
    );
  }

  void _focusChanged() {
    final t = _typing;
    if (t == null || !identical(t, session.typing)) return;
    if (_focus.hasFocus) {
      t.held = false;
    } else if (!t.held && !_away) {
      // Typing ends where the keys go elsewhere, unless they went to the
      // controls under the pages.
      unawaited(_end());
    }
  }

  /// Whether another program has the keys: they come back to the text with
  /// the window.
  static bool get _away => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => false,
    _ => true,
  };

  /// The keys come back from the controls under the pages: a moment later,
  /// once a list that was open has closed and given the focus back to its
  /// button.
  void _refocus() {
    final t = _typing;
    if (t == null || !t.refocus) return;
    t.refocus = false;
    _focusBack?.cancel();
    _focusBack = Timer(const Duration(milliseconds: 150), () {
      if (mounted && _typing != null) _focus.requestFocus();
    });
  }

  Future<void> _end({bool keep = true}) async {
    if (_ending || session.typing == null) return;
    _ending = true;
    if (_composing) _text.clearComposing();
    try {
      final t = await attempt(context, () => session.endTyping(keep: keep));
      if (t != null && mounted) widget.onTyped?.call(t, keep);
    } finally {
      _ending = false;
    }
  }

  /// Ctrl Z goes back in what was typed here; once nothing is left of that,
  /// the step before it is taken back.
  void _undo() {
    if (_typing?.busy ?? true) return;
    if (_trail.back() case final was?) {
      _text.value = was;
    } else {
      widget.onUndo?.call();
    }
  }

  void _redo() {
    if (_typing?.busy ?? true) return;
    if (_trail.on() case final next?) {
      _text.value = next;
    } else {
      widget.onRedo?.call();
    }
  }

  /// Keys that have to know where in the text they are.
  static final _placed = {
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.backspace,
    LogicalKeyboardKey.delete,
    LogicalKeyboardKey.home,
    LogicalKeyboardKey.end,
    LogicalKeyboardKey.pageUp,
    LogicalKeyboardKey.pageDown,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
  };

  /// Keys that mean something else on a page than in a field of one line.
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final t = _typing;
    if (t == null || event is KeyUpEvent) return KeyEventResult.ignored;
    // An input method that puts a word together has all the keys.
    if (_composing) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keys = HardwareKeyboard.instance;
    final repeated = event is KeyRepeatEvent;
    if (key == LogicalKeyboardKey.escape && t.breaks) {
      session.breakTyping(false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (session.shaping != null) {
        unawaited(session.endShaping(keep: false).catchError((_) => null));
      } else {
        unawaited(_end(keep: false));
      }
      return KeyEventResult.handled;
    }
    // While the paragraph is being split or joined, a letter finds its place
    // in what comes of it; these keys do not.
    if (t.busy && _placed.contains(key)) return KeyEventResult.handled;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (!repeated) {
        unawaited(_enter(t, done: keys.isControlPressed || commandPressed));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) {
      // A page has no tabs, and the typing does not end for one.
      return KeyEventResult.handled;
    }
    if (commandPressed &&
        key == LogicalKeyboardKey.keyK &&
        widget.onLink != null &&
        (t.from != t.to || session.typedLink != null)) {
      if (!repeated) widget.onLink!();
      return KeyEventResult.handled;
    }
    if (commandPressed && keys.isShiftPressed && !keys.isAltPressed) {
      // Ctrl > and Ctrl <: the key is the same, but some systems name it by
      // what it writes with Shift.
      final by = switch (key) {
        LogicalKeyboardKey.period || LogicalKeyboardKey.greater => 1,
        LogicalKeyboardKey.comma || LogicalKeyboardKey.less => -1,
        _ => 0,
      };
      if (by != 0) {
        _size(by);
        return KeyEventResult.handled;
      }
    }
    if (commandPressed && !keys.isShiftPressed && !keys.isAltPressed) {
      final bold = key == LogicalKeyboardKey.keyB;
      if (bold || key == LogicalKeyboardKey.keyI) {
        if (!repeated) {
          final now = session.typedStyle;
          unawaited(
            attempt(
              context,
              () => bold
                  ? session.restyle(bold: now.bold != true)
                  : session.restyle(italic: now.italic != true),
            ),
          );
        }
        return KeyEventResult.handled;
      }
    }
    final caret = _text.selection;
    final back = key == LogicalKeyboardKey.backspace;
    if (back && t.breaks) {
      session.breakTyping(false);
      return KeyEventResult.handled;
    }
    if ((back || key == LogicalKeyboardKey.delete) &&
        t.shapes &&
        caret.isValid &&
        caret.isCollapsed &&
        caret.extentOffset == (back ? 0 : _text.text.length)) {
      // No letter is there to take out, but the break between two
      // paragraphs. A key that is held down stops at it.
      if (!repeated && _text.text.isNotEmpty) {
        unawaited(attempt(context, () => session.joinTyping(next: !back)));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyY && commandPressed) {
      _redo();
      return KeyEventResult.handled;
    }
    final up = key == LogicalKeyboardKey.arrowUp;
    if (up || key == LogicalKeyboardKey.arrowDown) {
      final extend = keys.isShiftPressed;
      // Ctrl, or Option on a Mac: a paragraph at a time.
      final byParagraph = AppKeys.mac
          ? keys.isAltPressed
          : keys.isControlPressed;
      if (byParagraph) {
        _byParagraph(t, down: !up, extend: extend);
      } else if (AppKeys.mac && keys.isMetaPressed) {
        _moveTo(up ? 0 : _text.text.length, extend: extend);
      } else {
        _byLine(t, down: !up, extend: extend);
      }
      return KeyEventResult.handled;
    }
    final pageUp = key == LogicalKeyboardKey.pageUp;
    if (pageUp || key == LogicalKeyboardKey.pageDown) {
      if (keys.isShiftPressed) {
        _moveTo(pageUp ? 0 : _text.text.length, extend: true);
      } else {
        widget.onGo?.call(switch ((pageUp, commandPressed)) {
          (true, true) => Go.pageBack,
          (true, false) => Go.screenBack,
          (false, true) => Go.pageOn,
          (false, false) => Go.screenOn,
        });
      }
      return KeyEventResult.handled;
    }
    final left = key == LogicalKeyboardKey.arrowLeft;
    if ((left || key == LogicalKeyboardKey.arrowRight) &&
        !keys.isShiftPressed &&
        !(AppKeys.mac && keys.isMetaPressed) &&
        caret.isValid &&
        caret.isCollapsed &&
        caret.extentOffset == (left ? 0 : _text.text.length)) {
      if (!repeated) unawaited(_goBeyond(t, down: !left));
      return KeyEventResult.handled;
    }
    final home = key == LogicalKeyboardKey.home;
    if (AppKeys.mac && (home || key == LogicalKeyboardKey.end)) {
      // A Mac's Home and End show the start and the end of the file, and the
      // caret stays.
      if (keys.isShiftPressed) {
        _moveTo(home ? 0 : _text.text.length, extend: true);
      } else {
        widget.onGo?.call(home ? Go.first : Go.last);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// A line up or down, also into the next paragraph.
  void _byLine(Typing t, {required bool down, required bool extend}) {
    final to = _lineAway(t, down ? 1 : -1);
    if (to == null && !extend) {
      unawaited(_goBeyond(t, down: down, across: _column));
      return;
    }
    _moveTo(to ?? (down ? _text.text.length : 0), extend: extend);
    _columnAt = _text.selection.extentOffset;
  }

  /// To the start of the paragraph, and from there to that of the one before;
  /// down to the start of the next one, or on a Mac to the end of this one
  /// first.
  void _byParagraph(Typing t, {required bool down, required bool extend}) {
    final at = _text.selection.extentOffset, end = _text.text.length;
    if (extend || (down ? AppKeys.mac && at < end : at > 0)) {
      _moveTo(down ? end : 0, extend: extend);
      return;
    }
    unawaited(
      _goBeyond(t, down: down, toEnd: down && AppKeys.mac, whole: true),
    );
  }

  /// Where the line on the page that the caret is in starts, or ends.
  int _lineEdge(Typing t, {required bool forward}) {
    if (t.para.lines.isEmpty) return forward ? _text.text.length : 0;
    final (slot, _) = t.para.placeOf(t.extent);
    return t.para.offsetOf(slot, forward ? t.para.len[slot] : 0);
  }

  void _toLineEdge({required bool forward, required bool extend}) {
    final t = _typing;
    if (t == null || t.busy) return;
    _moveTo(_lineEdge(t, forward: forward), extend: extend);
  }

  void _deleteToLineEdge({required bool forward}) {
    final t = _typing;
    if (t == null || t.busy) return;
    final selection = _text.selection, text = _text.text;
    var from = selection.start, to = selection.end;
    if (selection.isCollapsed) {
      final edge = _lineEdge(t, forward: forward);
      forward ? to = edge : from = edge;
    }
    if (from >= to) return;
    _text.value = TextEditingValue(
      text: text.replaceRange(from, to, ''),
      selection: TextSelection.collapsed(offset: from),
    );
  }

  /// The next size of letters up or down, for what is selected or all of it.
  void _size(int by) {
    final now = session.typedStyle.size;
    if (now == null) return;
    final to = by > 0
        ? textSizes.where((s) => s > now + 0.05).firstOrNull
        : textSizes.where((s) => s < now - 0.05).lastOrNull;
    if (to != null) {
      unawaited(attempt(context, () => session.restyle(size: to)));
    }
  }

  /// The caret leaves the paragraph for the one after it ([down]) or before
  /// it: to the place [across] the page, or to its near end. Where all of a
  /// paragraph is a step ([whole]), to its start, or its end ([toEnd]).
  Future<void> _goBeyond(
    Typing t, {
    required bool down,
    double? across,
    bool whole = false,
    bool toEnd = false,
  }) async {
    if (t.fresh != null || t.busy) return;
    final next = await session.lineBeyond(down: down).catchError((_) => null);
    if (!mounted || !identical(session.typing, t)) return;
    if (next == null) {
      if (whole && down) _moveTo(_text.text.length, extend: false);
      return;
    }
    final (page, line) = next;
    final typed = await attempt(context, () => session.startTyping(page, line));
    if (typed == null || !identical(session.typing, typed)) return;
    final para = typed.para;
    if (para.lines.isEmpty) return;
    var to = (whole ? !toEnd : down) ? 0 : typed.want.length;
    if (across != null) {
      final slot = down ? 0 : para.lines.length - 1;
      final on = session.lineNow(para.pages[slot], para.lines[slot]);
      if (on != null) {
        final box = on.quad.bounds;
        to = para.offsetOf(
          slot,
          on.caretNear(across, (box.top + box.bottom) / 2),
        );
      }
    }
    session.moveCaret(to, to);
    _column = across;
    _columnAt = across == null ? null : to;
  }

  /// Enter splits the paragraph where the caret is; what is selected gives
  /// way to the break. At its end the next letter starts another one under
  /// it. When it is [done], and in new text, what was typed is kept and the
  /// typing ends.
  Future<void> _enter(Typing t, {required bool done}) async {
    final selection = _text.selection;
    if (!done && t.fresh == null && !t.shapes) {
      session.hintTyping(
        t.start.fixed ?? 'No other paragraph can start in this one.',
      );
      return;
    }
    if (!done && t.shapes && selection.isValid) {
      final at = selection.start;
      final first = _text.text.substring(0, at);
      final second = _text.text.substring(selection.end);
      if (first.trim().isNotEmpty && second.trim().isNotEmpty) {
        if (!selection.isCollapsed) {
          _text.value = TextEditingValue(
            text: first + second,
            selection: TextSelection.collapsed(offset: at),
          );
        }
        await attempt(context, () => session.splitTyping(at));
        return;
      }
      if (first.trim().isNotEmpty && selection.isCollapsed) {
        // At the end, after any space there.
        final end = _text.text.length;
        _text.selection = TextSelection.collapsed(offset: end);
        session.breakTyping(true);
      } else {
        session.hintTyping(
          'There are no words before the cursor to make a paragraph of.',
        );
      }
      return;
    }
    await _end();
  }

  /// The place straight above or below the caret, a line away: from the last
  /// line on a page, on the first one of the next. Null past the first line
  /// of the paragraph and the last.
  int? _lineAway(Typing t, int by) {
    final para = t.para;
    if (para.lines.isEmpty) return t.extent;
    final (slot, index) = para.placeOf(t.extent);
    if (_columnAt != t.extent) _column = null;
    if (session.lineNow(para.pages[slot], para.lines[slot]) case final on?) {
      _column ??= on.caret(index).$1;
    }
    final to = slot + by;
    if (to < 0 || to >= para.lines.length) return null;
    final from = session.lineNow(para.pages[slot], para.lines[slot]);
    final next = session.lineNow(para.pages[to], para.lines[to]);
    if (from == null || next == null) return t.extent;
    final x = _column ?? from.caret(index).$1;
    final was = from.quad.bounds, box = next.quad.bounds;
    // As far along the line, when that is in another column or on another
    // page.
    final elsewhere =
        para.pages[slot] != para.pages[to] || (box.top - was.top) * by < 0;
    final across = elsewhere ? x - was.left + box.left : x;
    _column = across;
    return para.offsetOf(
      to,
      next.caretNear(across, (box.top + box.bottom) / 2),
    );
  }

  void _moveTo(int to, {required bool extend}) {
    final selection = _text.selection;
    final place = to.clamp(0, _text.text.length);
    _text.selection = extend && selection.isValid
        ? selection.copyWith(extentOffset: place)
        : TextSelection.collapsed(offset: place);
  }

  static const _unseen = Color(0x00000000);

  @override
  Widget build(BuildContext context) => _typing == null
      ? const SizedBox.shrink()
      : Stack(
          clipBehavior: Clip.none,
          fit: StackFit.expand,
          children: [
            _field(context),
            if (_pending.isNotEmpty)
              Positioned(
                // The caret is in the middle of this box.
                left: 12,
                top: 0,
                child: IgnorePointer(
                  child: Container(
                    key: const ValueKey('typing-pending'),
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(
                      color: widget.dark ? nightSheet : context.sheet,
                      border: Border(
                        bottom: BorderSide(color: context.accent, width: 1.5),
                      ),
                    ),
                    child: Text(
                      _pending,
                      maxLines: 1,
                      softWrap: false,
                      style: context.body.copyWith(
                        fontSize: widget.height * 0.8,
                        height: 1.25,
                        color: widget.dark ? nightInk : sheetInk,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );

  Widget _field(BuildContext context) => IgnorePointer(
    child: Actions(
      actions: {
        UndoTextIntent: CallbackAction<UndoTextIntent>(
          onInvoke: (_) {
            _undo();
            return null;
          },
        ),
        CopySelectionTextIntent: _CopyAction(this),
        // Home and End, Command and an arrow on a Mac, and what else the
        // system has for a line.
        ExtendSelectionToLineBreakIntent:
            CallbackAction<ExtendSelectionToLineBreakIntent>(
              onInvoke: (intent) {
                _toLineEdge(
                  forward: intent.forward,
                  extend: !intent.collapseSelection,
                );
                return null;
              },
            ),
        ExpandSelectionToLineBreakIntent:
            CallbackAction<ExpandSelectionToLineBreakIntent>(
              onInvoke: (intent) {
                _toLineEdge(forward: intent.forward, extend: true);
                return null;
              },
            ),
        DeleteToLineBreakIntent: CallbackAction<DeleteToLineBreakIntent>(
          onInvoke: (intent) {
            _deleteToLineEdge(forward: intent.forward);
            return null;
          },
        ),
        ExtendSelectionVerticallyToAdjacentLineIntent:
            CallbackAction<ExtendSelectionVerticallyToAdjacentLineIntent>(
              onInvoke: (intent) {
                if (_typing case final t? when !t.busy) {
                  _byLine(
                    t,
                    down: intent.forward,
                    extend: !intent.collapseSelection,
                  );
                }
                return null;
              },
            ),
        RedoTextIntent: CallbackAction<RedoTextIntent>(
          onInvoke: (_) {
            _redo();
            return null;
          },
        ),
      },
      child: FieldKeys(
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _key,
          child: EditableText(
            key: const ValueKey('page-typing'),
            groupId: TypingField.group,
            controller: _text,
            focusNode: _focus,
            style: TextStyle(
              fontSize: widget.height * 0.8,
              height: 1,
              color: _unseen,
            ),
            cursorColor: _unseen,
            backgroundCursorColor: _unseen,
            selectionColor: _unseen,
            showCursor: false,
            selectAllOnFocus: false,
            rendererIgnoresPointer: true,
            autocorrect: false,
            enableSuggestions: false,
            maxLines: 1,
            inputFormatters: [
              // A paragraph is one run of text: no breaks.
              FilteringTextInputFormatter.deny(
                RegExp(r'[\n\r\t]'),
                replacementString: ' ',
              ),
            ],
            onSubmitted: (_) => unawaited(_end()),
          ),
        ),
      ),
    ),
  );
}

/// Copies or cuts what is picked in the text, unless the file's owner does
/// not allow its text to be copied out.
class _CopyAction extends Action<CopySelectionTextIntent> {
  final _TypingFieldState field;
  _CopyAction(this.field);

  @override
  Object? invoke(CopySelectionTextIntent intent) {
    if (field.session.info.mayCopy) return callingAction?.invoke(intent);
    unawaited(
      attempt(field.context, () async {
        throw const Refused(
          'This file\'s owner does not allow its text to be copied out.',
        );
      }),
    );
    return null;
  }
}

/// The way back through what is typed into one paragraph, and on again: a
/// word at a time, or all the letters that were taken out in one go.
class _Trail {
  final _back = <TextEditingValue>[], _on = <TextEditingValue>[];
  TextEditingValue _now = TextEditingValue.empty;

  /// Where the next letter has to go to belong to the same step, and whether
  /// letters go in. Null when the next change is a step of its own.
  (int, bool)? _open;

  /// Starts anew from what a paragraph reads.
  void start(TextEditingValue value) {
    _back.clear();
    _on.clear();
    _now = value;
    _open = null;
  }

  void add(TextEditingValue value) {
    final was = _now, text = value.text;
    _now = value;
    if (text == was.text) return;
    final caret = was.selection, end = value.selection.extentOffset;
    final grows = text.length > was.text.length;
    final at = caret.isValid && caret.isCollapsed ? caret.extentOffset : -1;
    // A new word is a step; so is each piece an input method puts in, and
    // each letter of a script that is written without spaces.
    final word =
        grows &&
        end > 1 &&
        end <= text.length &&
        (text[end - 1] != ' ' && text[end - 2] == ' ' ||
            text.length - was.text.length > 1 ||
            _unspaced(text.codeUnitAt(end - 1)));
    if (_open != (at, grows) || word) _back.add(was);
    _open = (end, grows);
    _on.clear();
  }

  static bool _unspaced(int c) =>
      (c >= 0x2E80 && c <= 0xD7FF) || (c >= 0xF900 && c <= 0xFFEF);

  TextEditingValue? back() => _step(_back, _on);
  TextEditingValue? on() => _step(_on, _back);

  TextEditingValue? _step(
    List<TextEditingValue> from,
    List<TextEditingValue> to,
  ) {
    if (from.isEmpty) return null;
    to.add(_now);
    _open = null;
    return _now = from.removeLast();
  }
}
