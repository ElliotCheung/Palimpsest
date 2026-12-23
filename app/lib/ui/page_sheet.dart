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
///
/// With the move tool, a click picks the paragraph or the picture under it
/// and a drag takes it elsewhere; the arrow keys move it a point at a time.
/// A picked picture has a handle at each corner to size it by. Whatever
/// waits to be put on a page ([DocSession.placing]) goes where the next
/// click is.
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

  /// "Save the picture as…" was chosen from the menu of a picture.
  final ValueChanged<PickedDrawing>? onSavePicture;

  const PageSheet({
    super.key,
    required this.session,
    required this.images,
    required this.page,
    required this.zoom,
    this.onAddress,
    this.onSuggestion,
    this.onTyped,
    this.onSavePicture,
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

  // A drag: text being selected, the picked thing being moved, a picture
  // being sized by one of its corners, or the width of new text drawn out.
  Offset? _dragFrom, _dragTo;
  bool _moving = false;
  int? _corner; // 0 upper left, 1 upper right, 2 lower right, 3 lower left
  Box? _sized;
  bool _drawingWidth = false;
  bool _overPicked = false;
  int? _overCorner;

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
  Typing? _adopted;
  Timer? _focusBack;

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
    HardwareKeyboard.instance.addHandler(_arrowKey);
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
    _focusBack?.cancel();
    HardwareKeyboard.instance.removeHandler(_arrowKey);
    session.removeListener(_sessionChanged);
    widget.images.watch(page).removeListener(_redraw);
    // A page scrolled far away keeps what was typed on it.
    if (_typing != null && !session.disposed) {
      unawaited(session.endTyping().catchError((_) => null));
    }
    _typed.dispose();
    _typeFocus.dispose();
    _menu.dispose();
    super.dispose();
  }

  // -----------------------------------------------------------------
  // Typing on the page.

  void _typedChanged() {
    final t = _typing;
    if (t == null) return;
    if (_typed.text != t.want) session.type(_typed.text);
    final selection = _typed.selection;
    if (selection.isValid) {
      t
        ..from = selection.start
        ..to = selection.end;
    }
    _showCaret();
  }

  void _focusChanged() {
    final t = _typing;
    if (t == null) return;
    if (_typeFocus.hasFocus) {
      t.held = false;
    } else if (!t.held) {
      // Typing ends where the keys go elsewhere, unless they went to the
      // font controls under the page.
      unawaited(_endTyping());
    }
  }

  /// Typing the session began by itself (new text put on the page, or a
  /// paragraph taken up again after its font changed) gets the keys.
  void _adopt() {
    final t = _typing;
    if (identical(t, _adopted)) return;
    _adopted = t;
    if (t == null) return;
    final end = t.want.length;
    _typed.value = TextEditingValue(
      text: t.want,
      selection: TextSelection(
        baseOffset: t.from.clamp(0, end),
        extentOffset: t.to.clamp(0, end),
      ),
    );
    _anchor = t.from.clamp(0, end);
    if (!t.held) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_typing, t) && !t.held) {
          _typeFocus.requestFocus();
        }
      });
    }
    _showCaret();
  }

  /// The arrow keys move what the move tool has picked on this page, a
  /// point at a time (ten with Shift).
  bool _arrowKey(KeyEvent event) {
    if (!mounted || event is KeyUpEvent || session.tool != Tool.move) {
      return false;
    }
    final picked = session.picked;
    if (picked == null ||
        picked.page != page ||
        (picked is! PickedBlock && picked is! PickedDrawing)) {
      return false;
    }
    final key = event.logicalKey;
    final (dx, dy) = switch (key) {
      LogicalKeyboardKey.arrowLeft => (-1.0, 0.0),
      LogicalKeyboardKey.arrowRight => (1.0, 0.0),
      LogicalKeyboardKey.arrowUp => (0.0, -1.0),
      LogicalKeyboardKey.arrowDown => (0.0, 1.0),
      _ => (0.0, 0.0),
    };
    if (dx == 0 && dy == 0) return false;
    // Not while the keys belong to a text field or a dialog.
    final focus = FocusManager.instance.primaryFocus?.context;
    if (focus != null &&
        (focus.widget is EditableText ||
            focus.findAncestorWidgetOfExactType<EditableText>() != null)) {
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final by = HardwareKeyboard.instance.isShiftPressed ? 10.0 : 1.0;
    unawaited(_moveBy(picked, dx * by, dy * by));
    return true;
  }

  Future<void> _moveBy(Picked picked, double dx, double dy) =>
      attempt(context, () async {
        if (picked is PickedBlock) {
          await session.move(
            page,
            lines: [for (final l in picked.lines) l.line],
            dx: dx,
            dy: dy,
          );
        } else if (picked is PickedLine) {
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
    _adopted = t;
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
    _adopt();
    _refocus();
    if (_typing == null) _blink?.cancel();
    setState(() {});
  }

  /// After the font was set from the controls under the page, the keys come
  /// back here: a moment later, once the list that was open has closed and
  /// given the focus back to its button.
  void _refocus() {
    final t = _typing;
    if (t == null || !t.refocus) return;
    t.refocus = false;
    _focusBack?.cancel();
    _focusBack = Timer(const Duration(milliseconds: 150), () {
      if (mounted && identical(_typing, t)) _typeFocus.requestFocus();
    });
  }

  /// Asks for what this page needs and has not got: its links and fields,
  /// and its lines when they can be picked or an assistant points at them.
  void _read() {
    if (session.locked || session.disposed) return;
    unawaited(session.extras(page).catchError((_) {}));
    if (session.modelNow(page) == null &&
        (session.tool != Tool.read ||
            session.placing != null ||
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

  final _menu = FlyoutController();

  /// A right click on a picture: what can be done with it apart from the
  /// tools, whichever of them is in use.
  Future<void> _menuAt(Offset local, Offset global) async {
    if (widget.onSavePicture == null || session.placing != null) return;
    final (x, y) = _points(local);
    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    final drawing = model.drawingAt(x, y);
    if (drawing == null || !drawing.isImage) return;
    final picked = PickedDrawing(page, drawing);
    await _menu.showFlyout<void>(
      position: global,
      placementMode: FlyoutPlacementMode.bottomLeft,
      builder: (context) => MenuFlyout(
        items: [
          MenuFlyoutItem(
            key: const ValueKey('picture-save'),
            leading: const Icon(AppIcons.save_copy, size: 16),
            text: const Text('Save the picture as…'),
            onPressed: () => widget.onSavePicture?.call(picked),
          ),
        ],
      ),
    );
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

    // What waits to be put on a page goes where the click is.
    final placing = session.placing;
    if (placing is PlacingText) {
      await attempt(context, () => session.putText(page, x, y));
      return;
    }
    if (placing is PlacingPicture) {
      await attempt(
        context,
        () => session.putPicture(
          page,
          placing.file,
          x: x,
          y: y,
          width: placing.signature ? _signatureWidth : null,
          signature: placing.signature,
        ),
      );
      return;
    }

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

    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    if (session.tool == Tool.move) {
      // The paragraph or the picture under the click; a second click in a
      // picked paragraph narrows it to the line.
      final thing = _thingAt(model, x, y);
      final picked = session.picked;
      if (thing is PickedBlock &&
          picked is PickedBlock &&
          picked.page == page &&
          picked.whole &&
          picked.lines.any((l) => l.line == thing.at.line)) {
        session.pick(PickedBlock(page, [thing.at], thing.at));
      } else {
        session.pick(thing);
      }
      return;
    }
    // Editing: a caret in the text under the click, or else the picture.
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

  /// How wide a signature is when it is first put on a page, in points.
  static const _signatureWidth = 150.0;

  /// What the move tool picks at a point: the paragraph the line there is
  /// in, or else the picture.
  Picked? _thingAt(PageModel model, double x, double y) {
    final line = model.lineAt(x, y);
    if (line != null) {
      // Of a paragraph that goes on in the next column, the part in the
      // column pointed at: the two stand apart, and move apart.
      final para = model.paraOf(line);
      final lines = [
        if (para != null)
          for (final i in para.partOf(line.line))
            if (i < model.lines.length) model.lines[i],
      ];
      return PickedBlock(page, lines.isEmpty ? [line] : lines, line);
    }
    final drawing = model.drawingAt(x, y);
    return drawing == null ? null : PickedDrawing(page, drawing);
  }

  /// The picked thing of this page, if the point is on it.
  bool _onPicked(double x, double y) => switch (session.picked) {
    PickedLine(page: final p, :final line) =>
      p == page && line.quad.contains(x, y),
    PickedBlock(page: final p, :final box) => p == page && box.contains(x, y),
    PickedDrawing(page: final p, :final drawing) =>
      p == page && drawing.quad.contains(x, y),
    _ => false,
  };

  /// The corner of the picked picture a point of this sheet is on, if any.
  int? _cornerAt(Offset local) {
    final picked = session.picked;
    if (picked is! PickedDrawing ||
        picked.page != page ||
        session.tool == Tool.read) {
      return null;
    }
    final box = picked.drawing.quad.bounds;
    final z = widget.zoom;
    final corners = [
      Offset(box.left * z, box.top * z),
      Offset(box.right * z, box.top * z),
      Offset(box.right * z, box.bottom * z),
      Offset(box.left * z, box.bottom * z),
    ];
    for (final (i, c) in corners.indexed) {
      if ((c - local).distance <= 8) return i;
    }
    return null;
  }

  /// The picked picture's box with corner [corner] dragged to a point: the
  /// corner across from it stays, and so does the picture's shape unless
  /// Shift is held.
  Box _sizedTo(Box from, int corner, double x, double y) {
    final right = corner == 1 || corner == 2, low = corner >= 2;
    final ox = right ? from.left : from.right,
        oy = low ? from.top : from.bottom;
    var w = right ? x - ox : ox - x, h = low ? y - oy : oy - y;
    if (!HardwareKeyboard.instance.isShiftPressed &&
        from.width > 0 &&
        from.height > 0) {
      final scale = w / from.width > h / from.height
          ? w / from.width
          : h / from.height;
      w = from.width * scale;
      h = from.height * scale;
    }
    if (w < 4) w = 4;
    if (h < 4) h = 4;
    return Box(
      right ? ox : ox - w,
      low ? oy : oy - h,
      right ? ox + w : ox,
      low ? oy + h : oy,
    );
  }

  void _dragStart(Offset local) {
    final (x, y) = _points(local);
    _dragFrom = local;
    _dragTo = local;
    _corner = null;
    _sized = null;
    _drawingWidth = false;
    if (session.placing != null) {
      // New text takes the width that is drawn out for it.
      _drawingWidth = session.placing is PlacingText;
      _moving = false;
      setState(() {});
      return;
    }
    if (_cornerAt(local) case final corner?) {
      _corner = corner;
      _moving = false;
      setState(() {});
      return;
    }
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
    if (session.tool == Tool.move) {
      // A drag that starts on something picks it up, picked before or not.
      if (!_onPicked(x, y) && model != null) {
        final thing = _thingAt(model, x, y);
        if (thing != null) session.pick(thing);
      }
      _moving = _onPicked(x, y);
    } else if (session.tool == Tool.edit) {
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
    final picked = session.picked;
    if (_corner != null && picked is PickedDrawing) {
      final (x, y) = _points(local);
      setState(
        () => _sized = _sizedTo(picked.drawing.quad.bounds, _corner!, x, y),
      );
      return;
    }
    if (_drawingWidth) {
      setState(() {});
      return;
    }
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
    final sized = _sized, drewWidth = _drawingWidth;
    _dragFrom = _dragTo = null;
    _moving = false;
    _corner = null;
    _sized = null;
    _drawingWidth = false;
    setState(() {});
    final had = session.picked;
    if (sized != null && had is PickedDrawing) {
      final was = had.drawing.quad.bounds;
      if ((sized.width - was.width).abs() < 0.5 &&
          (sized.height - was.height).abs() < 0.5) {
        return;
      }
      await attempt(
        context,
        () => session.resize(page, had.drawing.drawing, sized),
      );
      return;
    }
    if (drewWidth && from != null && to != null) {
      final (ax, ay) = _points(from);
      final (bx, by) = _points(to);
      final width = (bx - ax).abs();
      await attempt(
        context,
        () => session.putText(
          page,
          ax < bx ? ax : bx,
          ay < by ? ay : by,
          // A short drag is a click with a shaky hand: one line.
          width: width < 24 ? null : width,
        ),
      );
      return;
    }
    if (!moving || from == null || to == null) return;
    final dx = (to.dx - from.dx) / widget.zoom,
        dy = (to.dy - from.dy) / widget.zoom;
    if (dx.abs() < 0.5 && dy.abs() < 0.5) return;
    final picked = session.picked;
    if (picked != null) await _moveBy(picked, dx, dy);
  }

  void _pointerAt(Offset local) {
    final (x, y) = _points(local);
    Object? hover;
    var action =
        _fieldAt(x, y) != null ||
        (session.tool == Tool.read && _linkAt(x, y) != null) ||
        _suggestionAt(x, y) != null;
    var text = false;
    final corner = _cornerAt(local);
    final overPicked = session.tool != Tool.read && _onPicked(x, y);
    if (session.placing != null) {
      action = false;
    } else if (session.tool == Tool.move) {
      final model = session.modelNow(page);
      hover = model?.lineAt(x, y) ?? model?.drawingAt(x, y);
    } else if (session.tool == Tool.edit) {
      final model = session.modelNow(page);
      final line = model?.lineAt(x, y);
      // Text that can be typed in shows the text cursor and no frame.
      text = line != null && line.editable;
      hover = text ? null : (line ?? model?.drawingAt(x, y));
      action = action || hover != null;
    }
    if (!identical(hover, _hover) ||
        action != _overAction ||
        text != _overText ||
        corner != _overCorner ||
        overPicked != _overPicked) {
      setState(() {
        _hover = hover;
        _overAction = action;
        _overText = text;
        _overCorner = corner;
        _overPicked = overPicked;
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
    final model = session.modelNow(page);
    // What the pointer is over: with the move tool, all of its paragraph.
    final hoverQuads = <Quad>[
      if (_hover case final PageDrawing drawing) drawing.quad,
      if (_hover case final PageLine line)
        if (session.tool == Tool.move && model != null)
          ...switch (_thingAt(
            model,
            (line.quad.points[0] + line.quad.points[4]) / 2,
            (line.quad.points[1] + line.quad.points[5]) / 2,
          )) {
            PickedBlock(:final lines) => [for (final l in lines) l.quad],
            _ => [line.quad],
          }
        else
          line.quad,
    ];
    final pickedQuads = switch (picked) {
      PickedLine(page: final p, :final line) when p == page => [line.quad],
      PickedBlock(page: final p, :final lines) when p == page => [
        for (final l in lines) l.quad,
      ],
      PickedDrawing(page: final p, :final drawing) when p == page => [
        drawing.quad,
      ],
      _ => const <Quad>[],
    };
    Box? widthBox;
    if (_drawingWidth && _dragFrom != null && _dragTo != null) {
      final (ax, ay) = _points(_dragFrom!);
      final (bx, by) = _points(_dragTo!);
      widthBox = Box(
        ax < bx ? ax : bx,
        ay < by ? ay : by,
        ax < bx ? bx : ax,
        ay < by ? by : ay,
      );
    }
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
      caret = _caretAt(typing, at);
      if (caret == null && typing.para.lines.isEmpty) {
        if (typing.fresh case final fresh?) {
          // New text with nothing typed yet: the caret stands where it
          // will start.
          final z = widget.zoom;
          caret = (
            Offset(fresh.x * z, (fresh.y + fresh.size * 1.2) * z),
            Offset(fresh.x * z, fresh.y * z),
          );
        }
      }
      caret ??= _lastCaret;
      _lastCaret = caret;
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
          cursor: session.placing != null
              ? SystemMouseCursors.precise
              : _overCorner != null
              ? (_overCorner!.isEven
                    ? SystemMouseCursors.resizeUpLeftDownRight
                    : SystemMouseCursors.resizeUpRightDownLeft)
              : session.tool == Tool.move && (_overPicked || _hover != null)
              ? SystemMouseCursors.move
              : _overAction
              ? SystemMouseCursors.click
              : session.tool == Tool.read || _overText
              ? SystemMouseCursors.text
              : SystemMouseCursors.basic,
          onHover: (e) => _pointerAt(e.localPosition),
          onExit: (_) {
            if (_hover != null ||
                _overAction ||
                _overPicked ||
                _overCorner != null) {
              setState(() {
                _hover = null;
                _overAction = false;
                _overPicked = false;
                _overCorner = null;
              });
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            onTapUp: (d) => _tap(d.localPosition),
            onSecondaryTapUp: (d) => _menuAt(d.localPosition, d.globalPosition),
            onPanStart: (d) => _dragStart(d.localPosition),
            onPanUpdate: (d) => _dragUpdate(d.localPosition),
            onPanEnd: (_) => _dragEnd(),
            onPanCancel: () => _dragEnd(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Where the menu of a picture hangs from.
                FlyoutTarget(controller: _menu, child: const SizedBox.expand()),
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
                    picked: pickedQuads,
                    // A picture's corners can be dragged to size it.
                    corners:
                        picked is PickedDrawing &&
                            picked.page == page &&
                            session.tool != Tool.read &&
                            !_moving
                        ? (_sized ?? picked.drawing.quad.bounds)
                        : null,
                    sized: _sized,
                    widthBox: widthBox,
                    pickedField: picked is PickedField && picked.page == page
                        ? picked.field.box
                        : null,
                    drag: drag,
                    hover: hoverQuads,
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
  final List<Quad> picked, hover;

  /// The box whose corners show handles; the box a picture is being sized
  /// to; the width being drawn out for new text.
  final Box? corners, sized, widthBox;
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
    required this.corners,
    required this.sized,
    required this.widthBox,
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
    for (final q in hover) {
      if (picked.any((p) => identical(p, q))) continue;
      canvas.drawPath(
        _path(q),
        line
          ..color = accent.withValues(alpha: .45)
          ..strokeWidth = 1,
      );
    }
    if (sized == null) {
      for (final q in picked) {
        final path = _path(q, drag);
        canvas.drawPath(path, fill..color = accentSoft);
        canvas.drawPath(
          path,
          line
            ..color = accent
            ..strokeWidth = 1.5,
        );
      }
    }
    for (final b in [sized, widthBox]) {
      if (b == null) continue;
      canvas.drawRect(_rect(b), fill..color = accentSoft);
      canvas.drawRect(
        _rect(b),
        line
          ..color = accent
          ..strokeWidth = 1.5,
      );
    }
    if (corners case final box?) {
      for (final c in [
        Offset(box.left, box.top),
        Offset(box.right, box.top),
        Offset(box.right, box.bottom),
        Offset(box.left, box.bottom),
      ]) {
        final r = Rect.fromCenter(center: c * zoom, width: 8, height: 8);
        canvas.drawRect(r, fill..color = accent);
        canvas.drawRect(
          r,
          line
            ..color = accentSoft
            ..strokeWidth = 1,
        );
      }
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
