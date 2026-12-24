import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';

import '../host.dart';
import '../session.dart';
import 'dialogs.dart';

/// Takes the keys for the paragraph that is typed in ([DocSession.typing]),
/// on whichever pages its words stand. Nothing of it is seen: it holds the
/// text and what is selected of it, the engine sets the paragraph again after
/// each key, and the sheets draw the caret where the engine put the letters.
///
/// Enter splits the paragraph; Backspace at its start and Delete at its end
/// join it with the one there. Ctrl Enter keeps what was typed and is done,
/// Escape puts it back.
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

  const TypingField({
    super.key,
    required this.session,
    required this.height,
    this.onTyped,
    this.onUndo,
    this.onRedo,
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
    if (value.text != t.want) session.type(value.text);
    final selection = value.selection;
    if (selection.isValid) {
      session.moveCaret(selection.baseOffset, selection.extentOffset);
    }
    // What an input method is still putting together is no step yet.
    if (!_composing) _trail.add(value);
  }

  bool get _composing {
    final composing = _text.value.composing;
    return composing.isValid && !composing.isCollapsed;
  }

  /// The caret was moved by a click on a sheet.
  void _caretMoved() {
    final t = _typing;
    if (t == null || !identical(t, session.typing)) return;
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
    } else if (!t.held) {
      // Typing ends where the keys go elsewhere, unless they went to the
      // controls under the pages.
      unawaited(_end());
    }
  }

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
    final caret = _text.selection;
    final back = key == LogicalKeyboardKey.backspace;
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
      _moveTo(_lineAway(t, up ? -1 : 1), extend: keys.isShiftPressed);
      return KeyEventResult.handled;
    }
    final home = key == LogicalKeyboardKey.home;
    if ((home || key == LogicalKeyboardKey.end) && !keys.isControlPressed) {
      if (t.para.lines.isNotEmpty) {
        final (slot, _) = t.para.placeOf(t.extent);
        _moveTo(
          t.para.offsetOf(slot, home ? 0 : t.para.len[slot]),
          extend: keys.isShiftPressed,
        );
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Enter splits the paragraph where the caret is; what is selected gives
  /// way to the break. Where that leaves nothing on one side of it, and when
  /// it is [done], what was typed is kept and the typing ends.
  Future<void> _enter(Typing t, {required bool done}) async {
    final selection = _text.selection;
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
    }
    await _end();
  }

  /// The place straight above or below the caret, a line away: from the last
  /// line on a page, on the first one of the next.
  int _lineAway(Typing t, int by) {
    final para = t.para;
    if (para.lines.isEmpty) return t.extent;
    final (slot, index) = para.placeOf(t.extent);
    final to = slot + by;
    if (to < 0) return 0;
    if (to >= para.lines.length) return _text.text.length;
    final from = session.lineNow(para.pages[slot], para.lines[slot]);
    final next = session.lineNow(para.pages[to], para.lines[to]);
    if (from == null || next == null) return t.extent;
    final (x, _, _, _) = from.caret(index);
    final was = from.quad.bounds, box = next.quad.bounds;
    // As far along the line, when that is in another column or on another
    // page.
    final elsewhere =
        para.pages[slot] != para.pages[to] || (box.top - was.top) * by < 0;
    return para.offsetOf(
      to,
      next.caretNear(
        elsewhere ? x - was.left + box.left : x,
        (box.top + box.bottom) / 2,
      ),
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
      : IgnorePointer(
          child: Actions(
            actions: {
              UndoTextIntent: CallbackAction<UndoTextIntent>(
                onInvoke: (_) {
                  _undo();
                  return null;
                },
              ),
              CopySelectionTextIntent: _CopyAction(this),
              RedoTextIntent: CallbackAction<RedoTextIntent>(
                onInvoke: (_) {
                  _redo();
                  return null;
                },
              ),
            },
            child: DefaultTextEditingShortcuts(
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
    final word =
        grows &&
        end > 1 &&
        end <= text.length &&
        text[end - 1] != ' ' &&
        text[end - 2] == ' ';
    if (_open != (at, grows) || word) _back.add(was);
    _open = (end, grows);
    _on.clear();
  }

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
