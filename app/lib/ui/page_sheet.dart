import 'dart:async';
import 'dart:math' as math;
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
import 'typing_field.dart';

/// One page of the document on its sheet of paper: the page as the engine
/// drew it, and over it what was found, what is selected or picked, and
/// what an assistant suggests. Clicks and drags mean what the tool in hand
/// says ([Tool]).
///
/// With the edit tool, a click in a paragraph puts a caret there, and what is
/// typed goes onto the page itself ([TypingField] takes the keys). A
/// paragraph that goes on on the next page is one: each sheet draws what
/// stands on its page of the caret and the selection, and a click on any of
/// them moves the caret.
///
/// With the move tool, a click picks the paragraph or the picture under it
/// and a drag takes it elsewhere; the arrow keys move it a point at a time.
/// A picked picture has a handle at each corner to size it by.
///
/// The paragraph that is typed in or picked has a frame round its block. The
/// handles at its sides and its foot give it another width and height, and
/// its text is set to them while they are dragged.
///
/// Whatever waits to be put on a page ([DocSession.placing]) goes where the
/// next click is.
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

  /// A click elsewhere has ended the typing: what was typed, and whether it
  /// was kept.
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

  /// Room between one sheet and the next, where they stand one under the
  /// other, each in the middle.
  static const gap = 16.0;

  @override
  State<PageSheet> createState() => _PageSheetState();
}

/// Where the frame of a paragraph's block is taken hold of.
enum _Grip {
  leftEdge(SystemMouseCursors.resizeLeftRight, left: true),
  rightEdge(SystemMouseCursors.resizeLeftRight, right: true),
  lowerEdge(SystemMouseCursors.resizeUpDown, foot: true),
  lowerLeft(SystemMouseCursors.resizeUpRightDownLeft, left: true, foot: true),
  lowerRight(SystemMouseCursors.resizeUpLeftDownRight, right: true, foot: true);

  /// The edges that go with the hand.
  final bool left, right, foot;
  final MouseCursor cursor;
  const _Grip(
    this.cursor, {
    this.left = false,
    this.right = false,
    this.foot = false,
  });

  bool get _corner => foot && (left || right);

  /// Where it is on [frame]: a square at a corner, a slim bar along an edge,
  /// which hides less of the text there.
  Rect on(Rect frame) => Rect.fromCenter(
    center: Offset(
      left
          ? frame.left
          : right
          ? frame.right
          : frame.center.dx,
      foot ? frame.bottom : frame.center.dy,
    ),
    width: _corner
        ? 8
        : foot
        ? math.min(22, frame.width / 2)
        : 5,
    height: _corner
        ? 8
        : foot
        ? 5
        : math.min(22, frame.height / 2),
  );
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

  // A paragraph's block being sized: what of its frame is held, and the
  // block as it was.
  _Grip? _grip, _overGrip;
  Box? _gripped;

  // The last click, to tell a double click.
  DateTime? _lastTapAt;
  Offset? _lastTapPoint;

  // Typing on the page: the caret's blink, and where a drag that selects
  // text began.
  Timer? _blink;
  bool _caretOn = true;
  bool _selecting = false;
  int? _anchor;
  bool _ending = false;

  @override
  void initState() {
    super.initState();
    _listen(session, widget.images, page);
    HardwareKeyboard.instance.addHandler(_arrowKey);
    if (_hasCaret) _blinkCaret();
    _read();
  }

  void _listen(DocSession session, PageImages images, int page) {
    session.addListener(_sessionChanged);
    session.caretMoves.addListener(_caretMoved);
    images.watch(page).addListener(_redraw);
  }

  void _unlisten(DocSession session, PageImages images, int page) {
    session.removeListener(_sessionChanged);
    session.caretMoves.removeListener(_caretMoved);
    images.watch(page).removeListener(_redraw);
  }

  @override
  void didUpdateWidget(PageSheet old) {
    super.didUpdateWidget(old);
    if (old.session != session || old.page != page) {
      _unlisten(old.session, old.images, old.page);
      _listen(session, widget.images, page);
      _hover = null;
    }
    _read();
  }

  @override
  void dispose() {
    _sharpen?.cancel();
    _blink?.cancel();
    HardwareKeyboard.instance.removeHandler(_arrowKey);
    _unlisten(session, widget.images, page);
    _menu.dispose();
    super.dispose();
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  void _sessionChanged() {
    if (!mounted) return;
    _read();
    setState(() {
      if (_hasCaret != (_blink?.isActive ?? false)) _blinkCaret();
    });
  }

  // -----------------------------------------------------------------
  // Typing on the page.

  /// Whether the caret of the text being typed is on this page.
  bool get _hasCaret => session.caret?.$1 == page;

  /// The caret blinks, if it is here, from the moment it came where it is.
  void _blinkCaret() {
    _blink?.cancel();
    _caretOn = true;
    if (!_hasCaret) return;
    _blink = Timer.periodic(const Duration(milliseconds: 530), (_) {
      if (mounted) setState(() => _caretOn = !_caretOn);
    });
  }

  void _caretMoved() {
    if (mounted) setState(_blinkCaret);
  }

  /// How far a point is outside [box], across and down.
  static (double, double) _outside(Box box, double x, double y) => (
    math.max(0, math.max(box.left - x, x - box.right)),
    math.max(0, math.max(box.top - y, y - box.bottom)),
  );

  /// The place in the text of [t] nearest to a point of page [on].
  int? _placeAt(Typing t, int on, double x, double y) {
    final para = t.para;
    if (para.pages.isEmpty) return null;
    if (on < para.pages.first) return 0;
    if (on > para.pages.last) return t.want.length;
    // In a paragraph that goes on in the next column, the one pointed at.
    var part = -1;
    var away = double.infinity;
    for (final (k, p) in para.parts.indexed) {
      if (p.page != on) continue;
      final (across, down) = _outside(p.box, x, y);
      if (across + down < away) (part, away) = (k, across + down);
    }
    (int, PageLine)? best;
    away = double.infinity;
    for (final (slot, number) in para.on(on)) {
      final line = session.lineNow(on, number);
      if (line == null || (part >= 0 && para.partAt(slot) != part)) continue;
      // Which line it is comes before how far along it.
      final (across, down) = _outside(line.quad.bounds, x, y);
      final far = down * 1000 + across;
      if (far < away) (best, away) = ((slot, line), far);
    }
    if (best == null) return null;
    final (slot, line) = best;
    return para.offsetOf(slot, line.caretNear(x, y)).clamp(0, t.want.length);
  }

  /// Whether a point of this page is in the paragraph [t] types in: on a line
  /// of it, or inside its block with no other text there.
  bool _inTyped(Typing t, double x, double y) {
    final own = [for (final (_, line) in t.para.on(page)) line];
    if (own.isEmpty) return false;
    final under = session.modelNow(page)?.lineAt(x, y);
    if (under != null) return own.contains(under.line);
    var blocks = [
      for (final p in t.para.parts)
        if (p.page == page) p.box,
    ];
    if (blocks.isEmpty) {
      final lines = [
        for (final line in own) ?session.lineNow(page, line)?.quad.bounds,
      ];
      if (lines.isNotEmpty) blocks = [boxAround(lines)];
    }
    final at = Offset(x, y) * widget.zoom;
    return blocks.any((b) => _frameOf(b).contains(at));
  }

  /// Puts the caret before place [at] of the text of [t], or selects the
  /// [word] there.
  void _caretTo(Typing t, int at, {bool word = false}) {
    var from = at, to = at;
    if (word) {
      bool inWord(int i) => i >= 0 && i < t.want.length && t.want[i] != ' ';
      while (inWord(from - 1)) {
        from--;
      }
      while (inWord(to)) {
        to++;
      }
    }
    session.moveCaret(from, to);
    // The keys may be at the controls under the pages.
    if (t.held) session.takeKeys();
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
    if (t == null || !mounted || !identical(session.typing, t)) return;
    final at = _placeAt(t, page, x, y) ?? t.want.length;
    _anchor = at;
    _caretTo(t, at, word: word);
  }

  /// Ends the typing for something else that was clicked.
  Future<void> _endTyping() async {
    if (_ending || session.typing == null) return;
    _ending = true;
    try {
      final t = await attempt(context, session.endTyping);
      if (t != null && mounted) widget.onTyped?.call(t, true);
    } finally {
      _ending = false;
    }
  }

  /// Where the sheet of page [other] starts, from this one, in pixels.
  Offset _sheetOf(int other) {
    final sizes = session.info.sizes;
    var down = 0.0;
    for (var p = page; p < other; p++) {
      down += sizes[p].$2 * widget.zoom + PageSheet.gap;
    }
    for (var p = other; p < page; p++) {
      down -= sizes[p].$2 * widget.zoom + PageSheet.gap;
    }
    return Offset((sizes[page].$1 - sizes[other].$1) / 2 * widget.zoom, down);
  }

  /// The page a point of this sheet is over, and where on it: a drag that
  /// began here may go on over the next one.
  (int, double, double) _pointOver(Offset local) {
    final pages = session.pageCount;
    var on = page;
    while (on + 1 < pages &&
        local.dy > _sheetOf(on + 1).dy - PageSheet.gap / 2) {
      on++;
    }
    while (on > 0 && local.dy < _sheetOf(on).dy - PageSheet.gap / 2) {
      on--;
    }
    final (x, y) = _points(local - _sheetOf(on));
    return (on, x, y);
  }

  // -----------------------------------------------------------------
  // The frame round the block of the paragraph in hand.

  /// The paragraph that is typed in or picked, over all its pages.
  PagePara? get _inHand => switch ((session.typing, session.picked)) {
    (final t?, _) => t.para,
    (null, PickedBlock(:final para, narrowed: false)) => para,
    _ => null,
  };

  /// The block on this page that can be given another width and height: the
  /// part of the paragraph in hand that was clicked, or that the caret is in.
  (PagePara, int)? get _block {
    if (session.locked ||
        !session.info.mayChange ||
        session.tool == Tool.read ||
        session.placing != null) {
      return null;
    }
    final para = _inHand;
    if (para == null) return null;
    final part = switch ((session.typing, session.picked)) {
      (final t?, _) when t.shapes => para.partAt(para.placeOf(t.extent).$1),
      (null, PickedBlock(:final part)) => part,
      _ => -1,
    };
    return part >= 0 && para.parts[part].page == page ? (para, part) : null;
  }

  /// The frame stands a little outside its text: beside it clear of the
  /// letters, above and below it between two lines.
  Rect _frameOf(Box b) => Rect.fromLTRB(
    b.left * widget.zoom - 6,
    b.top * widget.zoom - 2,
    b.right * widget.zoom + 6,
    b.bottom * widget.zoom + 2,
  );

  /// Where the frame of part [part] can be taken hold of. A single line is as
  /// high as its letters; where the paragraph goes on elsewhere, the height
  /// says how many lines stand here.
  static List<_Grip> _gripsOf(PagePara para, int part) {
    final (from, to) = para.linesOf(part);
    final high = to - from > 1 || part < para.parts.length - 1;
    return [
      for (final grip in _Grip.values)
        if (high || !grip.foot) grip,
    ];
  }

  /// What of the frame a point of this sheet is on, if anything.
  _Grip? _gripAt(Offset local) {
    final block = _block;
    if (block == null) return null;
    final (para, part) = block;
    final frame = _frameOf(para.parts[part].box);
    final (x, y) = _points(local);
    _Grip? best;
    // In the white round a handle the hand need not be exact. On words it has
    // to be: a drag over them selects them, or moves them.
    var away = session.modelNow(page)?.lineAt(x, y) == null ? 5.0 : 0.0;
    for (final grip in _gripsOf(para, part)) {
      final r = grip.on(frame);
      final (across, down) = _outside(
        Box(r.left, r.top, r.right, r.bottom),
        local.dx,
        local.dy,
      );
      final d = Offset(across, down).distance;
      if (d <= away) (best, away) = (grip, d);
    }
    return best;
  }

  // -----------------------------------------------------------------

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

    // A handle that was only clicked: what stands under it, if anything does.
    if (_gripAt(local) != null &&
        session.modelNow(page)?.lineAt(x, y) == null) {
      return;
    }

    final suggested = _suggestionAt(x, y);
    if (suggested != null && widget.onSuggestion != null) {
      await _endTyping();
      if (mounted) widget.onSuggestion!(suggested);
      return;
    }

    final field = _fieldAt(x, y);
    if (field != null) {
      await _endTyping();
      if (!mounted) return;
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

    if (session.typing case final t? when _inTyped(t, x, y)) {
      if (_placeAt(t, page, x, y) case final at?) _caretTo(t, at, word: again);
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
        session.pick(
          PickedBlock(
            page,
            [thing.at],
            thing.at,
            narrowed: true,
            para: picked.para,
          ),
        );
      } else {
        session.pick(thing);
      }
      return;
    }
    // Editing: a caret in the text under the click, or else the picture.
    final line = model.lineAt(x, y);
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
    if (line != null) return PickedBlock.of(model, line);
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
    _moving = false;
    if (session.placing != null) {
      // New text takes the width that is drawn out for it.
      _drawingWidth = session.placing is PlacingText;
      setState(() {});
      return;
    }
    if (_cornerAt(local) case final corner?) {
      setState(() => _corner = corner);
      return;
    }
    if (_gripAt(local) case final grip?) {
      final (para, part) = _block!;
      if (session.startShaping(para, part)) {
        _grip = grip;
        _gripped = para.parts[part].box;
      }
      setState(() {});
      return;
    }
    final model = session.modelNow(page);
    final under = model?.lineAt(x, y);
    final typing = session.typing;
    final inTyped = typing != null && _inTyped(typing, x, y);
    if (session.tool == Tool.edit &&
        !HardwareKeyboard.instance.isAltPressed &&
        (inTyped || (under != null && under.editable))) {
      // A drag over text selects it, as in any text. (With Alt, the line
      // itself is moved.)
      _selecting = true;
      if (inTyped) {
        _anchor = _placeAt(typing, page, x, y);
        if (_anchor case final at?) _caretTo(typing, at);
      } else {
        _anchor = null;
        unawaited(_startTyping(under!, x, y));
      }
      setState(() {});
      return;
    }
    if (session.tool != Tool.read) {
      // A drag that starts on something picks it up, picked before or not.
      if (!_onPicked(x, y) && model != null) {
        final drawing = under == null ? model.drawingAt(x, y) : null;
        final thing = session.tool == Tool.move
            ? _thingAt(model, x, y)
            : under != null
            ? PickedLine(page, under)
            : drawing != null
            ? PickedDrawing(page, drawing)
            : null;
        if (thing != null) {
          unawaited(_endTyping());
          session.pick(thing);
        }
      }
      _moving = _onPicked(x, y);
    }
    setState(() {});
  }

  void _dragUpdate(Offset local) {
    if (_selecting) {
      final t = session.typing;
      if ((t, _anchor) case (final t?, final anchor?)) {
        final (on, x, y) = _pointOver(local);
        if (_placeAt(t, on, x, y) case final to?) {
          session.moveCaret(anchor, to);
        }
      }
      return;
    }
    if ((_grip, _gripped) case (final grip?, final was?)) {
      // The edge goes as far as the hand does, but not past the one across.
      final by = (local - _dragFrom!) / widget.zoom;
      session.shapeTo(
        left: grip.left ? math.min(was.left + by.dx, was.right - 12) : null,
        right: grip.right ? math.max(was.right + by.dx, was.left + 12) : null,
        bottom: grip.foot ? math.max(was.bottom + by.dy, was.top + 4) : null,
      );
      setState(() {});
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
    if (_grip != null) {
      setState(() {
        _grip = null;
        _gripped = null;
        _dragFrom = _dragTo = null;
      });
      final shaped = await attempt(context, session.endShaping);
      if (shaped?.trouble case final why? when mounted) {
        notify(context, why, severity: InfoBarSeverity.warning);
      }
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
    final corner = _cornerAt(local), grip = _gripAt(local);
    final overPicked = session.tool != Tool.read && _onPicked(x, y);
    if (session.placing != null) {
      action = false;
    } else if (session.tool == Tool.move) {
      final model = session.modelNow(page);
      hover = model?.lineAt(x, y) ?? model?.drawingAt(x, y);
    } else if (session.tool == Tool.edit) {
      final model = session.modelNow(page);
      final line = model?.lineAt(x, y);
      final typing = session.typing;
      // Text that can be typed in shows the text cursor and no frame.
      text =
          (line != null && line.editable) ||
          (typing != null && _inTyped(typing, x, y));
      hover = text ? null : (line ?? model?.drawingAt(x, y));
      action = action || hover != null;
    }
    if (!identical(hover, _hover) ||
        action != _overAction ||
        text != _overText ||
        corner != _overCorner ||
        grip != _overGrip ||
        overPicked != _overPicked) {
      setState(() {
        _hover = hover;
        _overAction = action;
        _overText = text;
        _overCorner = corner;
        _overGrip = grip;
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
    // The frame of the block in hand, and the outline of what else there is
    // of its paragraph on this page.
    final block = _block, shaping = session.shaping;
    Rect? frame;
    var grips = const <Rect>[];
    if ((_grip, _gripped, shaping) case (final grip?, final was?, final s?)) {
      // As the hand wants it: the text follows a moment later.
      final now = block == null ? was : block.$1.parts[block.$2].box;
      frame = _frameOf(
        Box(
          s.left ?? now.left,
          now.top,
          s.right ?? now.right,
          s.bottom ?? now.bottom,
        ),
      );
      grips = [grip.on(frame)];
    } else if (block case (
      final para,
      final part,
    ) when shaping == null && !_moving) {
      final around = frame = _frameOf(para.parts[part].box);
      grips = [for (final g in _gripsOf(para, part)) g.on(around)];
    }
    final outlines = [
      if (_inHand case final para? when !_moving)
        for (final (k, p) in para.parts.indexed)
          if (p.page == page && !(frame != null && k == block?.$2))
            _frameOf(p.box),
    ];
    // The caret and what is selected of the paragraph being typed in.
    Offset at(double x, double y) => Offset(x, y) * widget.zoom;
    final caret = switch (session.caret) {
      (final on, (final x0, final y0, final x1, final y1)) when on == page => (
        at(x0, y0),
        at(x1, y1),
      ),
      _ => null,
    };
    final typedSelection = <List<Offset>>[];
    if (session.typing case final t? when t.from < t.to) {
      for (final (slot, number) in t.para.on(page)) {
        final line = session.lineNow(page, number);
        final start = t.para.at[slot];
        final from = math.max(t.from, start) - start,
            to = math.min(t.to, start + t.para.len[slot]) - start;
        if (line == null || from >= to) continue;
        final (ax0, ay0, ax1, ay1) = line.caret(from);
        final (bx0, by0, bx1, by1) = line.caret(to);
        typedSelection.add([
          at(ax0, ay0),
          at(ax1, ay1),
          at(bx1, by1),
          at(bx0, by0),
        ]);
      }
    }
    return Semantics(
      label: 'Page ${page + 1}',
      container: true,
      child: TapRegion(
        groupId: TypingField.group,
        child: Container(
          key: ValueKey('page-$page'),
          width: size.width,
          height: size.height,
          decoration: BoxDecoration(
            color: context.sheet,
            boxShadow: const [
              BoxShadow(
                color: sheetShadow,
                blurRadius: 14,
                offset: Offset(0, 3),
              ),
            ],
          ),
          child: MouseRegion(
            cursor: session.placing != null
                ? SystemMouseCursors.precise
                : _overCorner != null
                ? (_overCorner!.isEven
                      ? SystemMouseCursors.resizeUpLeftDownRight
                      : SystemMouseCursors.resizeUpRightDownLeft)
                : _overGrip != null
                ? _overGrip!.cursor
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
                  _overGrip != null ||
                  _overCorner != null) {
                setState(() {
                  _hover = null;
                  _overAction = false;
                  _overPicked = false;
                  _overGrip = null;
                  _overCorner = null;
                });
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onTapUp: (d) => _tap(d.localPosition),
              onSecondaryTapUp: (d) =>
                  _menuAt(d.localPosition, d.globalPosition),
              onPanStart: (d) => _dragStart(d.localPosition),
              onPanUpdate: (d) => _dragUpdate(d.localPosition),
              onPanEnd: (_) => _dragEnd(),
              onPanCancel: () => _dragEnd(),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Where the menu of a picture hangs from.
                  FlyoutTarget(
                    controller: _menu,
                    child: const SizedBox.expand(),
                  ),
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
                      // While its block is sized, the frame says enough.
                      picked: shaping == null ? pickedQuads : const [],
                      framed: frame != null,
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
                      frame: frame,
                      grips: grips,
                      outlines: outlines,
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
                      caret: _caretOn || typedSelection.isNotEmpty
                          ? caret
                          : null,
                      ink: context.accent,
                    ),
                  ),
                ],
              ),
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

  /// Whether what is picked has a frame round it: its lines need no boxes of
  /// their own then.
  final bool framed;

  /// The box whose corners show handles; the box a picture is being sized
  /// to; the width being drawn out for new text.
  final Box? corners, sized, widthBox;

  /// The frame round a paragraph's block with its handles, and round what
  /// else there is of the paragraph: in this sheet's own pixels.
  final Rect? frame;
  final List<Rect> grips, outlines;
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
    required this.framed,
    required this.corners,
    required this.sized,
    required this.widthBox,
    required this.frame,
    required this.grips,
    required this.outlines,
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
        if (framed) continue;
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
    for (final r in outlines) {
      canvas.drawRect(
        r,
        line
          ..color = accent.withValues(alpha: .35)
          ..strokeWidth = 1,
      );
    }
    if (frame case final r?) {
      canvas.drawRect(
        r,
        line
          ..color = accent.withValues(alpha: .7)
          ..strokeWidth = 1,
      );
    }
    for (final r in [
      if (corners case final box?)
        for (final corner in [
          Offset(box.left, box.top),
          Offset(box.right, box.top),
          Offset(box.right, box.bottom),
          Offset(box.left, box.bottom),
        ])
          Rect.fromCenter(center: corner * zoom, width: 8, height: 8),
      ...grips,
    ]) {
      canvas.drawRect(r, fill..color = accent);
      canvas.drawRect(
        r,
        line
          ..color = accentSoft
          ..strokeWidth = 1,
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
