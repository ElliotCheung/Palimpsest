import 'dart:async';
import 'dart:ui' as ui;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/tokens.dart';

import '../session.dart';
import 'dialogs.dart';
import 'page_images.dart';
import 'theme.dart';

/// One page of the document on its sheet of paper: the page as the engine
/// drew it, and over it what was found, what is selected or picked, and
/// what an assistant suggests. Clicks and drags mean what the tool in hand
/// says ([Tool]).
///
/// With the edit tool, a click in a paragraph puts a caret there and what
/// is typed goes onto the page itself: the keys are taken by a text field
/// nobody sees, the engine sets the paragraph again after each of them, and
/// the caret and the selection are drawn where the engine put the letters.
class PageSheet extends StatefulWidget {
  final DocSession session;
  final PageImages images;
  final int page;

  /// Logical pixels to a point.
  final double zoom;

  /// A link to an address outside the file was clicked.
  final ValueChanged<String>? onAddress;

  /// A place an assistant suggests to change was clicked.
  final ValueChanged<Suggestion>? onSuggestion;

  /// Typing in a paragraph of this page has ended: what was typed, and
  /// whether it was kept.
  final void Function(Typing typed, bool kept)? onTyped;

  const PageSheet({
    super.key,
    required this.session,
    required this.images,
    required this.page,
    required this.zoom,
    this.onAddress,
    this.onSuggestion,
    this.onTyped,
  });

  @override
  State<PageSheet> createState() => _PageSheetState();
}

class _PageSheetState extends State<PageSheet> {
  DocSession get session => widget.session;
  int get page => widget.page;

  Timer? _sharpen;
  Object? _hover; // the PageLine or PageDrawing under the pointer
  bool _overAction = false;
  bool _overText = false;

  // A drag: text being selected, or the picked thing being moved.
  Offset? _dragFrom, _dragTo;
  bool _moving = false;

  // The last click, to tell a double click.
  DateTime? _lastTapAt;
  Offset? _lastTapPoint;

  // Typing on the page: the field that takes the keys, the caret's blink,
  // and where a drag that selects text began.
  final _typed = TextEditingController();
  final _typeFocus = FocusNode(debugLabel: 'typing on the page');
  Timer? _blink;
  bool _caretOn = true;
  bool _selecting = false;
  int? _anchor;
  bool _ending = false;
  (Offset, Offset)? _lastCaret;

  /// The paragraph of this page being typed in, if one is.
  Typing? get _typing {
    final t = session.typing;
    return t != null && t.page == page ? t : null;
  }

  @override
  void initState() {
    super.initState();
    session.addListener(_sessionChanged);
    widget.images.watch(page).addListener(_redraw);
    _typed.addListener(_typedChanged);
    _typeFocus.addListener(_focusChanged);
    _read();
  }

  @override
  void didUpdateWidget(PageSheet old) {
    super.didUpdateWidget(old);
    if (old.session != session || old.page != page) {
      old.session.removeListener(_sessionChanged);
      old.images.watch(old.page).removeListener(_redraw);
      session.addListener(_sessionChanged);
      widget.images.watch(page).addListener(_redraw);
      _hover = null;
    }
    _read();
  }

  @override
  void dispose() {
    _sharpen?.cancel();
    _blink?.cancel();
    session.removeListener(_sessionChanged);
    widget.images.watch(page).removeListener(_redraw);
    // A page scrolled far away keeps what was typed on it.
    if (_typing != null && !session.disposed) {
      unawaited(session.endTyping().catchError((_) => null));
    }
    _typed.dispose();
    _typeFocus.dispose();
    super.dispose();
  }

  // -----------------------------------------------------------------
  // Typing on the page.

  void _typedChanged() {
    final t = _typing;
    if (t == null) return;
    if (_typed.text != t.want) session.type(_typed.text);
    _showCaret();
  }

  void _focusChanged() {
    // Typing ends where the keys go elsewhere.
    if (!_typeFocus.hasFocus && _typing != null) unawaited(_endTyping());
  }

  void _showCaret() {
    _blink?.cancel();
    _caretOn = true;
    _blink = Timer.periodic(const Duration(milliseconds: 530), (_) {
      if (!mounted || _typing == null) {
        _blink?.cancel();
        return;
      }
      setState(() => _caretOn = !_caretOn);
    });
    if (mounted) setState(() {});
  }

  /// The line of the paragraph at, or level with, a point of the page.
  int? _slotAt(Typing t, PageModel m, double x, double y) {
    int? level;
    for (final (slot, li) in t.para.lines.indexed) {
      if (li >= m.lines.length) continue;
      final line = m.lines[li];
      if (line.quad.contains(x, y)) return slot;
      final box = line.quad.bounds;
      if (y >= box.top && y <= box.bottom) level = slot;
    }
    return level;
  }

  /// The place in the paragraph's text nearest to a point of the page.
  int? _offsetAt(Typing t, double x, double y, {bool near = false}) {
    final m = session.modelNow(page);
    if (m == null || t.para.lines.isEmpty) return null;
    var slot = _slotAt(t, m, x, y);
    if (slot == null) {
      if (!near) return null;
      // A drag that left the paragraph: the line nearest in height.
      var best = double.infinity;
      for (final (k, li) in t.para.lines.indexed) {
        if (li >= m.lines.length) continue;
        final box = m.lines[li].quad.bounds;
        final d = (y - (box.top + box.bottom) / 2).abs();
        if (d < best) {
          best = d;
          slot = k;
        }
      }
      if (slot == null) return null;
    }
    final line = m.lines[t.para.lines[slot]];
    final offset = t.para.offsetOf(slot, line.caretNear(x, y));
    return offset.clamp(0, t.want.length);
  }

  /// Where the caret before place [offset] is drawn, in this sheet's pixels.
  (Offset, Offset)? _caretAt(Typing t, int offset) {
    final m = session.modelNow(page);
    if (m == null || t.para.lines.isEmpty) return null;
    final (slot, index) = t.para.placeOf(offset);
    final li = t.para.lines[slot];
    if (li >= m.lines.length) return null;
    final (x0, y0, x1, y1) = m.lines[li].caret(index);
    final z = widget.zoom;
    return (Offset(x0 * z, y0 * z), Offset(x1 * z, y1 * z));
  }

  Future<void> _startTyping(
    PageLine line,
    double x,
    double y, {
    bool word = false,
  }) async {
    await _endTyping();
    if (!mounted) return;
    final t = await attempt(context, () => session.startTyping(page, line));
    if (t == null || !mounted) return;
    final at = _offsetAt(t, x, y, near: true) ?? t.original.length;
    _typed.value = TextEditingValue(
      text: t.original,
      selection: word
          ? _wordAt(t.original, at)
          : TextSelection.collapsed(offset: at),
    );
    _anchor = at;
    _typeFocus.requestFocus();
    _showCaret();
  }

  Future<void> _endTyping({bool keep = true}) async {
    if (_ending || _typing == null) return;
    _ending = true;
    try {
      final t = await attempt(context, () => session.endTyping(keep: keep));
      if (t != null && mounted) widget.onTyped?.call(t, keep);
    } finally {
      _ending = false;
    }
    _blink?.cancel();
    _selecting = false;
    _anchor = null;
    if (mounted) setState(() {});
  }

  static TextSelection _wordAt(String text, int at) {
    bool inWord(int i) => i >= 0 && i < text.length && text[i] != ' ';
    var from = at.clamp(0, text.length), to = from;
    while (inWord(from - 1)) {
      from--;
    }
    while (inWord(to)) {
      to++;
    }
    return TextSelection(baseOffset: from, extentOffset: to);
  }

  /// Keys that mean something else on a page than in a field of one line.
  KeyEventResult _typingKey(FocusNode node, KeyEvent event) {
    final t = _typing;
    if (t == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keys = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.escape) {
      unawaited(_endTyping(keep: false));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      unawaited(_endTyping());
      return KeyEventResult.handled;
    }
    final up = key == LogicalKeyboardKey.arrowUp;
    final home = key == LogicalKeyboardKey.home;
    if (up || key == LogicalKeyboardKey.arrowDown) {
      _moveCaret(_lineAway(t, up ? -1 : 1), keys.isShiftPressed);
      return KeyEventResult.handled;
    }
    if ((home || key == LogicalKeyboardKey.end) && !keys.isControlPressed) {
      final (slot, _) = t.para.placeOf(_typed.selection.extentOffset);
      if (t.para.lines.isNotEmpty) {
        _moveCaret(
          t.para.offsetOf(slot, home ? 0 : t.para.len[slot]),
          keys.isShiftPressed,
        );
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// The place straight above or below the caret, a line away.
  int _lineAway(Typing t, int by) {
    final at = _typed.selection.extentOffset;
    final m = session.modelNow(page);
    if (m == null || t.para.lines.isEmpty) return at;
    final (slot, index) = t.para.placeOf(at);
    final to = slot + by;
    if (to < 0) return 0;
    if (to >= t.para.lines.length) return _typed.text.length;
    final from = t.para.lines[slot], next = t.para.lines[to];
    if (from >= m.lines.length || next >= m.lines.length) return at;
    final (x, _, _, _) = m.lines[from].caret(index);
    final box = m.lines[next].quad.bounds;
    return t.para
        .offsetOf(to, m.lines[next].caretNear(x, (box.top + box.bottom) / 2))
        .clamp(0, _typed.text.length);
  }

  void _moveCaret(int to, bool extend) {
    final selection = _typed.selection;
    _typed.selection = extend && selection.isValid
        ? selection.copyWith(extentOffset: to)
        : TextSelection.collapsed(offset: to);
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  void _sessionChanged() {
    if (!mounted) return;
    _read();
    if (_typing == null) _blink?.cancel();
    setState(() {});
  }

  /// Asks for what this page needs and has not got: its links and fields,
  /// and its lines when they can be picked or an assistant points at them.
  void _read() {
    if (session.locked || session.disposed) return;
    unawaited(session.extras(page).catchError((_) {}));
    if (session.modelNow(page) == null &&
        (session.tool == Tool.edit ||
            session.waiting.any((s) => s.page == page))) {
      unawaited(session.model(page).then((_) {}, onError: (_) {}));
    }
  }

  /// Asks for the page's picture: at once when there is none or the page
  /// changed, a moment later when only the zoom did, so a turn of the wheel
  /// does not draw every step.
  void _wantImage(double devicePixelRatio) {
    final images = widget.images;
    final scale = images.scaleFor(page, widget.zoom, devicePixelRatio);
    final have = images.now(page);
    if (have == null || have.stamp != session.stamp(page)) {
      _sharpen?.cancel();
      images.want(page, scale);
      return;
    }
    if (have.scale == scale) return;
    _sharpen?.cancel();
    _sharpen = Timer(const Duration(milliseconds: 140), () {
      if (mounted) images.want(page, scale);
    });
  }

  (double, double) _points(Offset local) =>
      (local.dx / widget.zoom, local.dy / widget.zoom);

  PdfField? _fieldAt(double x, double y) {
    for (final f in session.fieldsNow(page)) {
      if (f.fillable && f.box.contains(x, y)) return f;
    }
    return null;
  }

  PageLink? _linkAt(double x, double y) {
    for (final l in session.linksNow(page)) {
      if (l.box.contains(x, y)) return l;
    }
    return null;
  }

  Suggestion? _suggestionAt(double x, double y) {
    for (final s in session.waiting) {
      if (s.page == page && (s.where?.contains(x, y) ?? false)) return s;
    }
    return null;
  }

  Future<void> _tap(Offset local) async {
    final (x, y) = _points(local);
    final now = DateTime.now();
    final again =
        _lastTapAt != null &&
        now.difference(_lastTapAt!) < const Duration(milliseconds: 400) &&
        (_lastTapPoint! - local).distance < 6;
    _lastTapAt = now;
    _lastTapPoint = local;

    final suggested = _suggestionAt(x, y);
    if (suggested != null && widget.onSuggestion != null) {
      widget.onSuggestion!(suggested);
      return;
    }

    final field = _fieldAt(x, y);
    if (field != null) {
      if (field.type == 'checkbox' || field.type == 'radio') {
        await attempt(
          context,
          () => session.setField(page, field.widget, on: !field.on),
        );
      } else {
        session.pick(PickedField(page, field));
      }
      return;
    }

    if (session.tool == Tool.read) {
      final link = _linkAt(x, y);
      if (link != null) {
        if (link.page case final to?) {
          session.goTo(to, y: link.y);
        } else if (link.uri case final address?) {
          widget.onAddress?.call(address);
        }
        return;
      }
      if (again) {
        await attempt(
          context,
          () => session.selectText(page, (x, y), (x, y), unit: 'words'),
        );
      } else {
        session.pick(null);
      }
      return;
    }

    // Editing: a caret in the text under the click, or else the picture.
    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    final line = model.lineAt(x, y);
    final typing = _typing;
    if (typing != null) {
      // In the paragraph being typed in, or level with one of its lines.
      final at = _offsetAt(typing, x, y);
      if (at != null) {
        _typed.selection = again
            ? _wordAt(_typed.text, at)
            : TextSelection.collapsed(offset: at);
        if (!_typeFocus.hasFocus) _typeFocus.requestFocus();
        return;
      }
    }
    if (line != null && line.editable) {
      await _startTyping(line, x, y, word: again);
      return;
    }
    await _endTyping();
    if (!mounted) return;
    if (line != null) {
      session.pick(PickedLine(page, line));
      return;
    }
    final drawing = model.drawingAt(x, y);
    session.pick(drawing == null ? null : PickedDrawing(page, drawing));
  }

  /// The picked thing of this page, if the point is on it.
  bool _onPicked(double x, double y) => switch (session.picked) {
    PickedLine(page: final p, :final line) =>
      p == page && line.quad.contains(x, y),
    PickedDrawing(page: final p, :final drawing) =>
      p == page && drawing.quad.contains(x, y),
    _ => false,
  };

  void _dragStart(Offset local) {
    final (x, y) = _points(local);
    _dragFrom = local;
    _dragTo = local;
    final model = session.modelNow(page);
    final under = model?.lineAt(x, y);
    final typing = _typing;
    final inTyped = typing != null && _offsetAt(typing, x, y) != null;
    if (session.tool == Tool.edit &&
        !HardwareKeyboard.instance.isAltPressed &&
        (inTyped || (under != null && under.editable))) {
      // A drag over text selects it, as in any text. (With Alt, the line
      // itself is moved.)
      _selecting = true;
      _moving = false;
      if (inTyped) {
        _anchor = _offsetAt(typing, x, y);
        _typed.selection = TextSelection.collapsed(offset: _anchor!);
        if (!_typeFocus.hasFocus) _typeFocus.requestFocus();
      } else {
        _anchor = null;
        unawaited(_startTyping(under!, x, y));
      }
      setState(() {});
      return;
    }
    if (session.tool == Tool.edit) {
      // A drag that starts on something picks it up, picked before or not.
      if (!_onPicked(x, y)) {
        final model = session.modelNow(page);
        final line = model?.lineAt(x, y);
        final drawing = line == null ? model?.drawingAt(x, y) : null;
        if (line != null) session.pick(PickedLine(page, line));
        if (drawing != null) session.pick(PickedDrawing(page, drawing));
      }
      _moving = _onPicked(x, y);
    } else {
      _moving = false;
    }
    setState(() {});
  }

  void _dragUpdate(Offset local) {
    if (_selecting) {
      final t = _typing;
      final anchor = _anchor;
      if (t != null && anchor != null) {
        final (x, y) = _points(local);
        final to = _offsetAt(t, x, y, near: true);
        if (to != null) {
          _typed.selection = TextSelection(
            baseOffset: anchor.clamp(0, _typed.text.length),
            extentOffset: to,
          );
        }
      }
      return;
    }
    _dragTo = local;
    if (session.tool == Tool.read && _dragFrom != null) {
      unawaited(
        session
            .selectText(page, _points(_dragFrom!), _points(local))
            .catchError((_) {}),
      );
    }
    setState(() {});
  }

  Future<void> _dragEnd() async {
    if (_selecting) {
      _selecting = false;
      _dragFrom = _dragTo = null;
      return;
    }
    final from = _dragFrom, to = _dragTo;
    final moving = _moving;
    _dragFrom = _dragTo = null;
    _moving = false;
    setState(() {});
    if (!moving || from == null || to == null) return;
    final dx = (to.dx - from.dx) / widget.zoom,
        dy = (to.dy - from.dy) / widget.zoom;
    if (dx.abs() < 0.5 && dy.abs() < 0.5) return;
    final picked = session.picked;
    await attempt(context, () async {
      if (picked is PickedLine) {
        await session.move(page, lines: [picked.line.line], dx: dx, dy: dy);
      } else if (picked is PickedDrawing) {
        await session.move(
          page,
          drawings: [picked.drawing.drawing],
          dx: dx,
          dy: dy,
        );
      }
    });
  }

  void _pointerAt(Offset local) {
    final (x, y) = _points(local);
    Object? hover;
    var action =
        _fieldAt(x, y) != null ||
        (session.tool == Tool.read && _linkAt(x, y) != null) ||
        _suggestionAt(x, y) != null;
    var text = false;
    if (session.tool == Tool.edit) {
      final model = session.modelNow(page);
      final line = model?.lineAt(x, y);
      // Text that can be typed in shows the text cursor and no frame.
      text = line != null && line.editable;
      hover = text ? null : (line ?? model?.drawingAt(x, y));
      action = action || hover != null;
    }
    if (!identical(hover, _hover) ||
        action != _overAction ||
        text != _overText) {
      setState(() {
        _hover = hover;
        _overAction = action;
        _overText = text;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final (w, h) = session.info.sizes[page];
    final size = Size(w * widget.zoom, h * widget.zoom);
    _wantImage(MediaQuery.devicePixelRatioOf(context));
    final image = widget.images.now(page);
    final picked = session.picked;
    final drag = _moving && _dragFrom != null && _dragTo != null
        ? (_dragTo! - _dragFrom!) / widget.zoom
        : Offset.zero;
    // The caret and what is selected of the paragraph being typed in.
    final typing = _typing;
    (Offset, Offset)? caret;
    final typedSelection = <List<Offset>>[];
    Rect? fieldBox;
    double fieldSize = 12;
    if (typing != null) {
      final selection = _typed.selection;
      final at = selection.isValid
          ? selection.extentOffset
          : _typed.text.length;
      caret = _caretAt(typing, at) ?? _lastCaret;
      _lastCaret = caret;
      final model = session.modelNow(page);
      if (selection.isValid && !selection.isCollapsed && model != null) {
        for (final (slot, li) in typing.para.lines.indexed) {
          if (li >= model.lines.length) continue;
          final from = typing.para.at[slot], to = from + typing.para.len[slot];
          final a = selection.start < from ? from : selection.start,
              b = selection.end > to ? to : selection.end;
          if (a >= b) continue;
          final (ax0, ay0, ax1, ay1) = model.lines[li].caret(a - from);
          final (bx0, by0, bx1, by1) = model.lines[li].caret(b - from);
          final z = widget.zoom;
          typedSelection.add([
            Offset(ax0 * z, ay0 * z),
            Offset(ax1 * z, ay1 * z),
            Offset(bx1 * z, by1 * z),
            Offset(bx0 * z, by0 * z),
          ]);
        }
      }
      if (caret != null) {
        final height = (caret.$1 - caret.$2).distance;
        fieldSize = height < 4 ? 4 : height * 0.8;
        fieldBox = Rect.fromLTWH(
          0,
          (caret.$2.dy < caret.$1.dy ? caret.$2.dy : caret.$1.dy),
          size.width,
          height < 4 ? 4 : height,
        );
      }
    }
    return Semantics(
      label: 'Page ${page + 1}',
      container: true,
      child: Container(
        key: ValueKey('page-$page'),
        width: size.width,
        height: size.height,
        decoration: BoxDecoration(
          color: context.sheet,
          boxShadow: const [
            BoxShadow(color: sheetShadow, blurRadius: 14, offset: Offset(0, 3)),
          ],
        ),
        child: MouseRegion(
          cursor: _overAction
              ? SystemMouseCursors.click
              : session.tool == Tool.read || _overText
              ? SystemMouseCursors.text
              : SystemMouseCursors.basic,
          onHover: (e) => _pointerAt(e.localPosition),
          onExit: (_) {
            if (_hover != null || _overAction) {
              setState(() {
                _hover = null;
                _overAction = false;
              });
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            onTapUp: (d) => _tap(d.localPosition),
            onPanStart: (d) => _dragStart(d.localPosition),
            onPanUpdate: (d) => _dragUpdate(d.localPosition),
            onPanEnd: (_) => _dragEnd(),
            onPanCancel: () => _dragEnd(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (image != null)
                  RawImage(
                    image: image.image,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.medium,
                  ),
                CustomPaint(
                  painter: _Marks(
                    zoom: widget.zoom,
                    hits: [
                      for (final (i, hit) in session.hits.indexed)
                        if (hit.page == page) (hit, i == session.hitAt),
                    ],
                    selection: picked is PickedText && picked.page == page
                        ? picked.quads
                        : const [],
                    picked: switch (picked) {
                      PickedLine(page: final p, :final line) when p == page =>
                        line.quad,
                      PickedDrawing(page: final p, :final drawing)
                          when p == page =>
                        drawing.quad,
                      _ => null,
                    },
                    pickedField: picked is PickedField && picked.page == page
                        ? picked.field.box
                        : null,
                    drag: drag,
                    hover: switch (_hover) {
                      final PageLine line => line.quad,
                      final PageDrawing drawing => drawing.quad,
                      _ => null,
                    },
                    fields: [
                      for (final f in session.fieldsNow(page))
                        if (f.fillable) f.box,
                    ],
                    suggested: [
                      for (final s in session.waiting)
                        if (s.page == page && s.where != null) s.where!,
                    ],
                    hitColor: context.warnSoft,
                    hitNow: context.warn,
                    selectionColor: context.fluent.selectionColor,
                    accent: context.accent,
                    accentSoft: context.accentSoft,
                    agent: context.agentMark,
                    agentSoft: context.agentSoft,
                    typedSelection: typedSelection,
                    caret: _caretOn || typedSelection.isNotEmpty ? caret : null,
                    ink: context.accent,
                  ),
                ),
                if (typing != null)
                  // Takes the keys and holds the text and the selection;
                  // nothing of it is seen. It sits on the caret's line, so
                  // that the view follows the caret and an input method
                  // opens beside it.
                  Positioned.fromRect(
                    rect: fieldBox ?? Rect.fromLTWH(0, 0, size.width, 12),
                    child: IgnorePointer(
                      child: DefaultTextEditingShortcuts(
                        child: Focus(
                          canRequestFocus: false,
                          skipTraversal: true,
                          onKeyEvent: _typingKey,
                          child: EditableText(
                            key: const ValueKey('page-typing'),
                            controller: _typed,
                            focusNode: _typeFocus,
                            style: TextStyle(
                              fontSize: fieldSize,
                              height: 1,
                              color: const Color(0x00000000),
                            ),
                            cursorColor: const Color(0x00000000),
                            backgroundCursorColor: const Color(0x00000000),
                            selectionColor: const Color(0x00000000),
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
                            onSubmitted: (_) => unawaited(_endTyping()),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// What is drawn over a page. Everything is given in points and scaled by
/// [zoom].
class _Marks extends CustomPainter {
  final double zoom;
  final List<(SearchHit, bool)> hits;
  final List<Quad> selection;
  final Quad? picked, hover;
  final Box? pickedField;
  final Offset drag;
  final List<Box> fields, suggested;
  final Color hitColor,
      hitNow,
      selectionColor,
      accent,
      accentSoft,
      agent,
      agentSoft,
      ink;

  /// What is selected of the paragraph being typed in, and its caret: all
  /// in this sheet's own pixels.
  final List<List<Offset>> typedSelection;
  final (Offset, Offset)? caret;

  _Marks({
    required this.zoom,
    required this.hits,
    required this.selection,
    required this.picked,
    required this.pickedField,
    required this.drag,
    required this.hover,
    required this.fields,
    required this.suggested,
    required this.hitColor,
    required this.hitNow,
    required this.selectionColor,
    required this.accent,
    required this.accentSoft,
    required this.agent,
    required this.agentSoft,
    required this.typedSelection,
    required this.caret,
    required this.ink,
  });

  Path _path(Quad q, [Offset by = Offset.zero]) {
    final p = q.points;
    return Path()
      ..moveTo((p[0] + by.dx) * zoom, (p[1] + by.dy) * zoom)
      ..lineTo((p[2] + by.dx) * zoom, (p[3] + by.dy) * zoom)
      ..lineTo((p[4] + by.dx) * zoom, (p[5] + by.dy) * zoom)
      ..lineTo((p[6] + by.dx) * zoom, (p[7] + by.dy) * zoom)
      ..close();
  }

  Rect _rect(Box b, [double grow = 0]) => Rect.fromLTRB(
    b.left * zoom,
    b.top * zoom,
    b.right * zoom,
    b.bottom * zoom,
  ).inflate(grow);

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint()..style = PaintingStyle.fill;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;

    // Fields that can be filled in: a soft tint, as paper forms have.
    for (final f in fields) {
      canvas.drawRect(_rect(f), fill..color = accentSoft);
    }
    // What was found: multiplied, so the words stay readable under it.
    for (final (hit, now) in hits) {
      for (final q in hit.quads) {
        canvas.drawPath(
          _path(q),
          fill
            ..color = now ? hitNow.withValues(alpha: .38) : hitColor
            ..blendMode = BlendMode.multiply,
        );
      }
    }
    for (final q in selection) {
      canvas.drawPath(
        _path(q),
        fill
          ..color = selectionColor
          ..blendMode = BlendMode.multiply,
      );
    }
    // What an assistant suggests to change: its gold laid over the words,
    // which stay readable under it, and a rule below.
    for (final b in suggested) {
      final r = _rect(b, 2);
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, const Radius.circular(3)),
        fill
          ..color = agentSoft
          ..blendMode = BlendMode.multiply,
      );
      canvas.drawLine(
        r.bottomLeft,
        r.bottomRight,
        line
          ..color = agent
          ..strokeWidth = 2,
      );
    }
    fill.blendMode = BlendMode.srcOver;
    if (hover != null && !identical(hover, picked)) {
      canvas.drawPath(
        _path(hover!),
        line
          ..color = accent.withValues(alpha: .45)
          ..strokeWidth = 1,
      );
    }
    if (picked != null) {
      final path = _path(picked!, drag);
      canvas.drawPath(path, fill..color = accentSoft);
      canvas.drawPath(
        path,
        line
          ..color = accent
          ..strokeWidth = 1.5,
      );
    }
    if (pickedField != null) {
      canvas.drawRect(
        _rect(pickedField!, 1),
        line
          ..color = accent
          ..strokeWidth = 1.5,
      );
    }
    for (final q in typedSelection) {
      canvas.drawPath(
        Path()..addPolygon(q, true),
        fill
          ..color = selectionColor
          ..blendMode = BlendMode.multiply,
      );
    }
    fill.blendMode = BlendMode.srcOver;
    if (caret case (final foot, final head)) {
      canvas.drawLine(
        foot,
        head,
        line
          ..color = ink
          ..strokeWidth = 1.4,
      );
    }
  }

  @override
  bool shouldRepaint(_Marks old) => true;
}

/// A page drawn small, for the list of pages.
class PageThumb extends StatefulWidget {
  final DocSession session;
  final PageImages images;
  final int page;
  final double width;
  const PageThumb({
    super.key,
    required this.session,
    required this.images,
    required this.page,
    required this.width,
  });

  @override
  State<PageThumb> createState() => _PageThumbState();
}

class _PageThumbState extends State<PageThumb> {
  @override
  void initState() {
    super.initState();
    widget.images.watch(widget.page).addListener(_redraw);
    widget.session.addListener(_redraw);
  }

  @override
  void didUpdateWidget(PageThumb old) {
    super.didUpdateWidget(old);
    if (old.page != widget.page || old.images != widget.images) {
      old.images.watch(old.page).removeListener(_redraw);
      widget.images.watch(widget.page).addListener(_redraw);
    }
    if (old.session != widget.session) {
      old.session.removeListener(_redraw);
      widget.session.addListener(_redraw);
    }
  }

  @override
  void dispose() {
    widget.images.watch(widget.page).removeListener(_redraw);
    widget.session.removeListener(_redraw);
    super.dispose();
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final (w, h) = widget.session.info.sizes[widget.page];
    final zoom = widget.width / w;
    widget.images.want(
      widget.page,
      widget.images.scaleFor(
        widget.page,
        zoom,
        MediaQuery.devicePixelRatioOf(context),
      ),
    );
    final ui.Image? image = widget.images.now(widget.page)?.image;
    return Container(
      width: widget.width,
      height: h * zoom,
      decoration: BoxDecoration(
        color: context.sheet,
        border: Border.all(color: context.stroke),
      ),
      child: image == null
          ? null
          : RawImage(
              image: image,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.medium,
            ),
    );
  }
}
