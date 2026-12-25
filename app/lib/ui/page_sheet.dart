import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import '../host.dart';
import '../session.dart';
import 'comments.dart';
import 'dialogs.dart';
import 'doc_page.dart' show DocActions, afterMenu;
import 'keys.dart';
import 'page_images.dart';
import 'pointers.dart';
import 'theme.dart';
import 'typing_field.dart';

/// One page of the document on its sheet of paper: the page as the engine
/// drew it, and over it what was found, what is selected or picked, and
/// what an assistant suggests. Clicks and drags mean what the tool in hand
/// says ([Tool]).
///
/// With the edit tool the words and the blocks they stand in are both at hand.
/// A click in a paragraph puts a caret there, and what is typed goes onto the
/// page itself ([TypingField] takes the keys). A paragraph that goes on on the
/// next page is one: each sheet draws what stands on its page of the caret and
/// the selection, and a click on any of them moves the caret.
///
/// A frame shows the block under the pointer. Its edge, and the grip beside
/// it, hold the block as a whole: a click there picks it, a drag takes it
/// elsewhere. What is picked moves with a drag anywhere on it, or with the
/// arrow keys, and lines up with what else stands on the page. A drag over
/// empty paper picks all it goes round; Shift and a click picks one more.
///
/// The frame of the block in hand has handles at its sides and its foot, which
/// give it another width and height; its text is set to them while they are
/// dragged. A picked picture has a handle at each corner.
///
/// Whatever waits to be put on a page ([DocSession.placing]) goes where the
/// next click is.
///
/// The mouse pointer says before the press what a click or a drag would do
/// there ([_PageSheetState._pointerFor], in the order of [_tap] and
/// [_dragStart]), and goes on saying it while the drag goes on.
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

  /// The suggestion that is gone through now, by its id.
  final String? reviewing;

  /// A click elsewhere has ended the typing: what was typed, and whether it
  /// was kept.
  final void Function(Typing typed, bool kept)? onTyped;

  /// The link [PageLink] of a page is to be changed.
  final void Function(int page, PageLink link)? onLink;

  /// What the menu of a right click offers besides, when the window gives it.
  final DocActions? actions;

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
    this.reviewing,
    this.onTyped,
    this.onSavePicture,
    this.onLink,
    this.actions,
  });

  /// Room between one sheet and the next, where they stand one under the
  /// other, each in the middle.
  static const gap = 16.0;

  @override
  State<PageSheet> createState() => _PageSheetState();
}

/// Where the frame of a paragraph's block is taken hold of.
enum _Grip {
  leftEdge(FrameEdge.left, left: true),
  rightEdge(FrameEdge.right, right: true),
  lowerEdge(FrameEdge.bottom, foot: true),
  lowerLeft(FrameEdge.bottomLeft, left: true, foot: true),
  lowerRight(FrameEdge.bottomRight, right: true, foot: true);

  /// The edges that go with the hand.
  final bool left, right, foot;
  final FrameEdge edge;
  const _Grip(
    this.edge, {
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
        ? 10
        : foot
        ? math.min(32, frame.width / 2)
        : 6,
    height: _corner
        ? 10
        : foot
        ? 6
        : math.min(32, frame.height / 2),
  );
}

class _PageSheetState extends State<PageSheet> {
  DocSession get session => widget.session;
  int get page => widget.page;

  Timer? _sharpen;
  Object? _hover; // the PageLine or PageDrawing under the pointer

  // The block the pointer is over, and how the pointer looks there.
  PickedBlock? _overBlock;
  MouseCursor _pointer = Pointers.arrow;

  // Where the mouse is on the screen, while it is over this page.
  Offset? _hoverAt;
  Timer? _resting;

  // A drag: text being selected, the picked thing being moved, a picture
  // being sized by one of its corners, or the width of new text drawn out.
  Offset? _dragFrom, _dragTo;
  bool _moving = false;
  int? _corner; // 0 upper left, 1 upper right, 2 lower right, 3 lower left
  Box? _sized;
  bool _drawingWidth = false;

  // A drag over empty paper: what it goes round is picked.
  bool _circling = false;

  // A note that is dragged to another place, and the comment the pointer is
  // over.
  PageComment? _carried, _overComment;

  // A paragraph's block being sized: what of its frame is held, and the
  // block as it was.
  _Grip? _grip;
  Box? _gripped;

  // The last click, to tell a double click and a triple one.
  DateTime? _lastTapAt;
  int _taps = 0;
  Offset? _lastTapPoint;

  // Typing on the page: the caret's blink, and where a drag that selects
  // text began.
  Timer? _blink;
  bool _caretOn = true;
  bool _selecting = false;
  int? _anchor;
  bool _ending = false;

  // Escape has put back what was dragged: the rest of the drag does nothing.
  bool _dropped = false;

  @override
  void initState() {
    super.initState();
    _listen(session, widget.images, page);
    HardwareKeyboard.instance.addHandler(_pickedKey);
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

  // The pages pass under a mouse that rests.
  ScrollPosition? _scrolls;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scrolls = Scrollable.maybeOf(context)?.position;
    if (identical(scrolls, _scrolls)) return;
    _scrolls?.removeListener(_rehover);
    _scrolls = scrolls?..addListener(_rehover);
  }

  @override
  void didUpdateWidget(PageSheet old) {
    super.didUpdateWidget(old);
    if (old.session != session || old.page != page) {
      _unlisten(old.session, old.images, old.page);
      _listen(session, widget.images, page);
      _hover = null;
      _overBlock = null;
    }
    _read();
  }

  @override
  void dispose() {
    _sharpen?.cancel();
    _blink?.cancel();
    _nudging?.cancel();
    _resting?.cancel();
    _scrolls?.removeListener(_rehover);
    if (session.stopDrag == _stopDrag) session.stopDrag = null;
    _scroller?.stopAutoScroll();
    _settleNudge();
    HardwareKeyboard.instance.removeHandler(_pickedKey);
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
    _rehover();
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
    if (word && t.want.isNotEmpty) {
      if (_taps > 2) {
        (from, to) = (0, t.want.length);
      } else {
        // As the system tells words, also where no spaces stand between them.
        final text = TextPainter(
          text: TextSpan(text: t.want),
          textDirection: TextDirection.ltr,
        )..layout();
        final found = text.getWordBoundary(
          TextPosition(offset: math.min(at, t.want.length - 1)),
        );
        text.dispose();
        if (found.isValid && !found.isCollapsed) {
          (from, to) = (found.start, found.end);
        }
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

  /// The paragraph in hand, or the one whose block waits to run on in
  /// another, when it runs through several.
  PagePara? get _linkedInHand {
    if (session.tool != Tool.edit) return null;
    return switch (session.placing) {
      PlacingBlock(:final from) => from.para,
      null => _inHand,
      _ => null,
    };
  }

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
    var away = session.modelNow(page)?.lineAt(x, y) == null ? 6.0 : 0.0;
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

  /// What of this page is picked and can be moved, sized and removed.
  Picked? get _held => switch (session.picked) {
    final PickedBlock b when b.page == page => b,
    final PickedDrawing d when d.page == page => d,
    final PickedSeveral m when m.page == page => m,
    _ => null,
  };

  /// The keys of what is picked on this page: the arrows move it a point at a
  /// time (ten with Shift), with Alt they size it, and Enter goes on to type
  /// in it.
  bool _pickedKey(KeyEvent event) {
    if (!mounted) return false;
    if (_modifiers.contains(event.logicalKey)) {
      // With Ctrl or Alt a click or a drag there means something else.
      _rehover();
      if (_moving || _carried != null || _corner != null) setState(() {});
      return false;
    }
    if (event is KeyUpEvent) return false;
    if (event.logicalKey == LogicalKeyboardKey.contextMenu ||
        (!AppKeys.mac &&
            event.logicalKey == LogicalKeyboardKey.f10 &&
            HardwareKeyboard.instance.isShiftPressed)) {
      return event is KeyDownEvent && _menuOfPicked();
    }
    if (session.tool != Tool.edit) return false;
    final picked = _held;
    if (picked == null || !session.info.mayChange) return false;
    // Not while the keys belong to a text field or a dialog.
    if (fieldHasKeys) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final key = event.logicalKey;
    final keys = HardwareKeyboard.instance;
    // A Mac's ⌘↑ goes to the start of the file.
    if (AppKeys.mac && keys.isMetaPressed) return false;
    if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        picked is PickedBlock) {
      if (event is KeyRepeatEvent ||
          commandPressed ||
          keys.isAltPressed ||
          !picked.at.editable) {
        return false;
      }
      final box = picked.at.quad.bounds;
      unawaited(_startTyping(picked.at, box.right, (box.top + box.bottom) / 2));
      return true;
    }
    final (dx, dy) = switch (key) {
      LogicalKeyboardKey.arrowLeft => (-1.0, 0.0),
      LogicalKeyboardKey.arrowRight => (1.0, 0.0),
      LogicalKeyboardKey.arrowUp => (0.0, -1.0),
      LogicalKeyboardKey.arrowDown => (0.0, 1.0),
      _ => (0.0, 0.0),
    };
    if (dx == 0 && dy == 0) return false;
    final by = keys.isShiftPressed ? 10.0 : 1.0;
    if (keys.isAltPressed) {
      _sizeBy(picked, dx * by, dy * by);
    } else {
      _nudge(picked, dx * by, dy * by);
    }
    return true;
  }

  static final _modifiers = {
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
  };

  /// The key for a menu: that of what is picked on this page, over it.
  bool _menuOfPicked() {
    final box = switch (session.picked) {
      final Picked p when _held != null => switch (p) {
        PickedBlock(:final at) => at.quad.bounds,
        _ => _boxOf(p),
      },
      PickedText(page: final on, :final quads) when on == page =>
        quads.first.bounds,
      PickedComment(:final comment) when comment.page == page =>
        comment.boxes.first,
      _ => null,
    };
    final sheet = context.findRenderObject() as RenderBox?;
    if (box == null || sheet == null || !sheet.attached || fieldHasKeys) {
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final at =
        Offset((box.left + box.right) / 2, (box.top + box.bottom) / 2) *
        widget.zoom;
    unawaited(_menuAt(at, sheet.localToGlobal(at)));
    return true;
  }

  // The arrow keys: how far what is picked is to go or to grow. All presses
  // that follow one another are one step.
  Picked? _nudged;
  Offset _nudgedBy = Offset.zero;
  bool _nudgeSizes = false;
  Timer? _nudging;

  void _nudge(Picked picked, double dx, double dy, {bool sizes = false}) {
    if (!identical(_nudged, picked) || _nudgeSizes != sizes) _settleNudge();
    setState(() {
      _nudged = picked;
      _nudgeSizes = sizes;
      _nudgedBy = sizes
          ? _nudgedBy + Offset(dx, dy)
          : _kept(_boxOf(picked), _nudgedBy + Offset(dx, dy));
    });
    _nudging?.cancel();
    _nudging = Timer(const Duration(milliseconds: 350), _settleNudge);
  }

  /// Takes the step the arrow keys asked for.
  void _settleNudge() {
    _nudging?.cancel();
    final picked = _nudged, by = _nudgedBy, sizes = _nudgeSizes;
    _nudged = null;
    _nudgedBy = Offset.zero;
    if (picked == null || by == Offset.zero || session.disposed) return;
    if (!mounted) {
      if (!sizes) unawaited(session.movePicked(picked, by.dx, by.dy));
      return;
    }
    setState(() {});
    if (!sizes) {
      unawaited(_moveBy(picked, by.dx, by.dy));
    } else if (picked is PickedDrawing) {
      final box = picked.drawing.quad.bounds;
      unawaited(
        attempt(
          context,
          () => session.resize(
            page,
            picked.drawing.drawing,
            Box(
              box.left,
              box.top,
              math.max(box.left + 4, box.right + by.dx),
              math.max(box.top + 4, box.bottom + by.dy),
            ),
          ),
        ),
      );
    }
  }

  /// Alt and an arrow key: the right edge or the foot goes with it. A
  /// paragraph follows at once, as under the hand.
  void _sizeBy(Picked picked, double dx, double dy) {
    if (picked is PickedDrawing) {
      // Its shape stays, whichever edge is asked for.
      final box = picked.drawing.quad.bounds;
      if (box.width <= 0 || box.height <= 0) return;
      final wide = dx != 0 ? dx : dy * box.width / box.height;
      _nudge(picked, wide, wide * box.height / box.width, sizes: true);
      return;
    }
    if (session.shaping == null) {
      final block = _block;
      if (block == null) return;
      final (para, part) = block;
      if (dy != 0 && !_gripsOf(para, part).contains(_Grip.lowerEdge)) return;
      if (!session.startShaping(para, part)) return;
      _keyed = para.parts[part].box;
    }
    final was = _keyed;
    final now = session.shaping;
    if (was == null || now == null) return;
    session.shapeTo(
      left: null,
      right: dx == 0
          ? now.right
          : math.max((now.right ?? was.right) + dx, was.left + 12),
      bottom: dy == 0
          ? now.bottom
          : math.max((now.bottom ?? was.bottom) + dy, was.top + 4),
    );
    _nudging?.cancel();
    _nudging = Timer(const Duration(milliseconds: 600), () {
      _keyed = null;
      if (mounted) unawaited(_endShaping());
    });
  }

  // The block as it was when the keys began to size it.
  Box? _keyed;

  Future<void> _endShaping() async {
    final shaped = await attempt(context, session.endShaping);
    if (shaped?.trouble case final why? when mounted) {
      notify(context, why, severity: InfoBarSeverity.warning);
    }
  }

  static Box _boxOf(Picked picked) => switch (picked) {
    PickedBlock(:final box) || PickedSeveral(:final box) => box,
    PickedDrawing(:final drawing) => drawing.quad.bounds,
    PickedLine(:final line) => line.quad.bounds,
    _ => const Box(0, 0, 0, 0),
  };

  /// How far [box] goes of [by]: it stays on the paper.
  Offset _kept(Box box, Offset by) {
    final (w, h) = session.info.sizes[page];
    double within(double by, double low, double high, double end) =>
        by.clamp(math.min(0, -low), math.max(0, end - high)).toDouble();
    return Offset(
      within(by.dx, box.left, box.right, w),
      within(by.dy, box.top, box.bottom, h),
    );
  }

  Future<void> _moveBy(Picked picked, double dx, double dy) =>
      attempt(context, () => session.movePicked(picked, dx, dy));

  // -----------------------------------------------------------------
  // The blocks of the page, and where each is taken hold of.

  PageModel? _blocksOf;
  List<PickedBlock> _blocks = const [];

  /// Every block of text of this page: a paragraph, the part of one that
  /// stands in one column, or a line that stands alone.
  List<PickedBlock> _allBlocks() {
    final model = session.modelNow(page);
    if (model == null) return const [];
    if (!identical(model, _blocksOf)) {
      _blocksOf = model;
      final seen = <int>{};
      _blocks = [
        for (final line in model.lines)
          if (!seen.contains(line.line))
            (() {
              final block = PickedBlock.of(model, line);
              seen.addAll([for (final l in block.lines) l.line, line.line]);
              return block;
            })(),
      ];
    }
    return _blocks;
  }

  /// The block in hand on this page, and the one near a point: with their
  /// frames, which the hand may take hold of.
  Iterable<(PickedBlock, Rect)> _holdable(Offset local) sync* {
    if (_block case (final para, final part)) {
      final model = session.modelNow(page);
      final (from, to) = para.linesOf(part);
      if (model != null && from < to && para.lines[from] < model.lines.length) {
        yield (
          PickedBlock.of(model, model.lines[para.lines[from]]),
          _frameOf(para.parts[part].box),
        );
      }
    }
    if (_blockNear(local) case final near?) yield (near, _frameOf(near.box));
  }

  /// The grip beside a [frame]: on its left, or on its right where words
  /// stand on the left. None where there is no room for it.
  Rect? _handleOf(Rect frame) {
    final model = session.modelNow(page);
    final wide = session.info.sizes[page].$1 * widget.zoom;
    for (final left in [frame.left - 17, frame.right + 3]) {
      final rect = Rect.fromLTWH(
        left,
        frame.top,
        14,
        frame.height.clamp(12, 20),
      );
      if (rect.left < 0 || rect.right > wide) continue;
      final free = [rect.topLeft, rect.topRight, rect.center, rect.bottomLeft]
          .every((at) {
            final (x, y) = _points(at);
            return model?.lineAt(x, y) == null;
          });
      if (free) return rect;
    }
    return null;
  }

  /// The block that is taken hold of at a point of this sheet: by its grip,
  /// or by the edge of its frame where no words stand.
  PickedBlock? _edgeAt(Offset local) {
    if (session.tool != Tool.edit ||
        session.placing != null ||
        !session.info.mayChange) {
      return null;
    }
    final (x, y) = _points(local);
    if (session.modelNow(page)?.lineAt(x, y) != null) return null;
    for (final (block, frame) in _holdable(local)) {
      if (_handleOf(frame)?.contains(local) ?? false) return block;
      if (frame.inflate(3).contains(local) &&
          !frame.deflate(3).contains(local)) {
        return block;
      }
    }
    return null;
  }

  /// The block to show a frame round for the pointer at a point: the one of
  /// the words there, or the one whose frame or grip is there.
  PickedBlock? _blockNear(Offset local) {
    if (session.tool != Tool.edit ||
        (session.placing != null && session.placing is! PlacingBlock) ||
        !session.info.mayChange) {
      return null;
    }
    final (x, y) = _points(local);
    final model = session.modelNow(page);
    if (model == null) return null;
    if (model.lineAt(x, y) case final line?) {
      return PickedBlock.of(model, line);
    }
    bool on(PickedBlock block) {
      final frame = _frameOf(block.box);
      return frame.inflate(3).contains(local) ||
          (_handleOf(frame)?.inflate(4).contains(local) ?? false);
    }

    // Where the frames of two are close together, the nearer one.
    PickedBlock? best;
    var away = double.infinity;
    for (final block in _allBlocks()) {
      if (!on(block)) continue;
      final (across, down) = _outside(block.box, x, y);
      if (across + down < away) (best, away) = (block, across + down);
    }
    return best;
  }

  // -----------------------------------------------------------------
  // Lining up with what else stands on the page.

  /// How far off what is moved by [by] still lines up with something, and
  /// where: lines to draw, in points. Ctrl held lets it go anywhere, Shift
  /// keeps it level or straight below.
  (Offset, List<(Offset, Offset)>) _alignedBy(Picked picked, Offset by) {
    final from = _boxOf(picked);
    final (level, upright) = (_isLevel(by), _isUpright(by));
    by = _kept(from, _straight(by));
    final model = session.modelNow(page);
    if (model == null || commandPressed) return (by, const []);
    final own = switch (picked) {
      PickedBlock(:final lines) => {for (final l in lines) l.line},
      PickedSeveral(:final lines) => {for (final l in lines) l.line},
      _ => const <int>{},
    };
    final ownDrawings = switch (picked) {
      PickedDrawing(:final drawing) => {drawing.drawing},
      PickedSeveral(:final drawings) => {for (final d in drawings) d.drawing},
      _ => const <int>{},
    };
    final others = [
      for (final b in _allBlocks())
        if (!b.lines.any((l) => own.contains(l.line))) b.box,
      for (final d in model.drawings)
        if (d.isImage && !ownDrawings.contains(d.drawing)) d.quad.bounds,
    ];
    final near = 5 / widget.zoom;
    final (w, _) = session.info.sizes[page];
    // Across: the left edges, the right ones, the middles; the page's own.
    (double, double, Box?)? across, down;
    void tryAt(double now, double to, Box? with_, {required bool x}) {
      if (x ? upright : level) return;
      final off = to - now;
      if (off.abs() > near) return;
      if (x) {
        if (across == null || off.abs() < across!.$1.abs()) {
          across = (off, to, with_);
        }
      } else if (down == null || off.abs() < down!.$1.abs()) {
        down = (off, to, with_);
      }
    }

    final l = from.left + by.dx, r = from.right + by.dx;
    final t = from.top + by.dy, b = from.bottom + by.dy;
    tryAt((l + r) / 2, w / 2, null, x: true);
    for (final o in others) {
      tryAt(l, o.left, o, x: true);
      tryAt(r, o.right, o, x: true);
      tryAt((l + r) / 2, (o.left + o.right) / 2, o, x: true);
      tryAt(t, o.top, o, x: false);
      tryAt(b, o.bottom, o, x: false);
    }
    final to = by + Offset(across?.$1 ?? 0, down?.$1 ?? 0);
    final now = Rect.fromLTRB(
      from.left,
      from.top,
      from.right,
      from.bottom,
    ).shift(to);
    final (_, h) = session.info.sizes[page];
    return (
      to,
      [
        if (across case (_, final x, final o))
          (
            Offset(x, math.min(now.top, o?.top ?? 0)),
            Offset(x, math.max(now.bottom, o?.bottom ?? h)),
          ),
        if (down case (_, final y, final o?))
          (
            Offset(math.min(now.left, o.left), y),
            Offset(math.max(now.right, o.right), y),
          ),
      ],
    );
  }

  /// Whether Shift keeps a drag that went this far on one line, across the
  /// page or down it: the way it went farther.
  static bool _isLevel(Offset by) =>
      HardwareKeyboard.instance.isShiftPressed && by.dx.abs() >= by.dy.abs();
  static bool _isUpright(Offset by) =>
      HardwareKeyboard.instance.isShiftPressed && by.dx.abs() < by.dy.abs();

  static Offset _straight(Offset by) => _isLevel(by)
      ? Offset(by.dx, 0)
      : _isUpright(by)
      ? Offset(0, by.dy)
      : by;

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
    if (have == null || !images.fresh(page)) {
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
      if (l.contains(x, y)) return l;
    }
    return null;
  }

  /// The comment at a point: a note before a mark, and the smaller of two.
  PageComment? _commentAt(double x, double y) {
    PageComment? best;
    double size(PageComment c) =>
        c.boxes.fold(c.marks ? 1e6 : 0, (n, b) => n + b.width * b.height);
    for (final c in session.commentsNow(page)) {
      if (c.contains(x, y) && (best == null || size(c) < size(best))) best = c;
    }
    return best;
  }

  /// One that a plain click picks: while editing, words are typed in though
  /// they are marked, and only a note is at hand.
  PageComment? _commentUnder(double x, double y) {
    final c = _commentAt(x, y);
    if (c == null || session.tool == Tool.read) return c;
    return c.kind == 'note' ? c : null;
  }

  Suggestion? _suggestionAt(double x, double y) {
    for (final s in session.waiting) {
      if (s.page == page && session.marksOf(s).any((b) => b.contains(x, y))) {
        return s;
      }
    }
    return null;
  }

  final _menu = FlyoutController();

  /// What a right click offers wherever it is: a comment there, the words that
  /// are selected, or the place itself.
  List<MenuFlyoutItemBase> _placeItems(double x, double y) {
    final actions = widget.actions;
    if (actions == null) return const [];
    final info = session.info;
    final comment = _commentAt(x, y);
    MenuFlyoutItem item(
      String key,
      IconData icon,
      String words,
      VoidCallback act,
    ) => MenuFlyoutItem(
      key: ValueKey(key),
      leading: Icon(icon, size: 16),
      text: Text(words),
      onPressed: act,
    );
    if (comment != null) {
      return [
        item(
          'comment-open',
          AppIcons.comment,
          comment.text.trim().isEmpty && comment.mayWrite && info.mayComment
              ? 'Write a comment'
              : 'Show the comment',
          () => session.pick(PickedComment(comment, write: true)),
        ),
        if (info.mayComment && comment.mayChange)
          item(
            'comment-delete',
            AppIcons.delete,
            'Remove the ${commentKind(comment.kind).$1.toLowerCase()}',
            () => unawaited(
              attempt(context, () => session.removeComment(comment)),
            ),
          ),
      ];
    }
    if (session.picked case PickedText(
      page: final on,
      :final quads,
      :final text,
    ) when on == page && quads.any((q) => q.contains(x, y))) {
      final top = quads.first.bounds.top;
      return [
        item('text-copy', AppIcons.copy, 'Copy', actions.copy),
        if (info.mayComment) ...[
          const MenuFlyoutSeparator(),
          for (final (kind, icon, words) in const [
            ('highlight', AppIcons.highlight, 'Highlight'),
            ('underline', AppIcons.underline, 'Underline'),
            ('strike', AppIcons.strike, 'Strike out'),
          ])
            item(
              'text-$kind',
              icon,
              words,
              () => unawaited(actions.mark(kind)),
            ),
          item(
            'text-comment',
            AppIcons.comment,
            'Comment on it',
            () => unawaited(actions.mark('highlight', write: true)),
          ),
        ],
        const MenuFlyoutSeparator(),
        item(
          'text-bookmark',
          AppIcons.bookmark,
          'Bookmark this place',
          () => unawaited(actions.bookmarkPlace(page, top, words: text)),
        ),
        if (info.mayArrange)
          item(
            'text-entry',
            AppIcons.outline,
            'Add to the contents…',
            () => afterMenu(actions.addEntry),
          ),
      ];
    }
    return [
      if (info.mayComment)
        item(
          'place-note',
          AppIcons.note,
          'Add a note here',
          () => unawaited(
            attempt(context, () => session.putNote(page, x - 10, y - 10)),
          ),
        ),
      item(
        'place-bookmark',
        AppIcons.bookmark,
        'Bookmark this place',
        () => unawaited(actions.bookmarkPlace(page, y)),
      ),
      if (info.mayArrange)
        item(
          'place-entry',
          AppIcons.outline,
          'Add to the contents…',
          () => afterMenu(() => actions.addEntry(at: (page, y))),
        ),
    ];
  }

  /// A right click: what can be done with a picture, a link or a block there
  /// apart from the tools, whichever of them is in use, and with the place.
  Future<void> _menuAt(Offset local, Offset global) async {
    if (session.placing != null) return;
    final (x, y) = _points(local);
    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    final drawing = model.drawingAt(x, y);
    final picked =
        drawing == null || !drawing.isImage || widget.onSavePicture == null
        ? null
        : PickedDrawing(page, drawing);
    final link = _linkAt(x, y);
    final more = _placeItems(x, y);
    // A block of text: its running on is asked for from here.
    final block = link == null && picked == null ? _blockNear(local) : null;
    if (block != null) {
      final para = await session
          .paragraph(page, block.at.line)
          .then<PagePara?>((p) => p, onError: (_) => null);
      if (!mounted) return;
      final whole = para == null || para.fixed != null
          ? null
          : PickedBlock(page, block.lines, block.at, para: para);
      if (whole == null && more.isEmpty) return;
      await _menu.showFlyout<void>(
        position: global,
        placementMode: FlyoutPlacementMode.bottomLeft,
        builder: (context) => paperMenu(context, [
          if (whole != null) ...[
            ...runOnItems(this.context, session, whole, pick: true),
            if (more.isNotEmpty) const MenuFlyoutSeparator(),
          ],
          ...more,
        ]),
      );
      return;
    }
    if (picked == null && link == null && more.isEmpty) return;
    final change =
        link != null &&
        link.link >= 0 &&
        widget.onLink != null &&
        session.info.mayChange;
    await _menu.showFlyout<void>(
      position: global,
      placementMode: FlyoutPlacementMode.bottomLeft,
      builder: (context) => paperMenu(context, [
        if (link != null)
          MenuFlyoutItem(
            key: const ValueKey('link-open'),
            leading: const Icon(AppIcons.link, size: 16),
            text: Text(
              link.page == null
                  ? 'Open the link'
                  : 'Go to page ${link.page! + 1}',
            ),
            onPressed: () => _followLink(link),
          ),
        if (change) ...[
          MenuFlyoutItem(
            key: const ValueKey('link-change'),
            leading: const Icon(AppIcons.edit, size: 16),
            text: const Text('Change the link…'),
            onPressed: () => unawaited(
              Future<void>.delayed(
                Duration.zero,
                () => widget.onLink?.call(page, link),
              ),
            ),
          ),
          MenuFlyoutItem(
            key: const ValueKey('link-remove'),
            leading: const Icon(AppIcons.delete, size: 16),
            text: const Text('Remove the link'),
            onPressed: () => unawaited(
              attempt(this.context, () => session.removeLink(page, link)),
            ),
          ),
        ],
        if (link != null && picked != null) const MenuFlyoutSeparator(),
        if (picked != null)
          MenuFlyoutItem(
            key: const ValueKey('picture-save'),
            leading: const Icon(AppIcons.save_copy, size: 16),
            text: const Text('Save the picture as…'),
            onPressed: () => widget.onSavePicture?.call(picked),
          ),
        if ((link != null || picked != null) && more.isNotEmpty)
          const MenuFlyoutSeparator(),
        ...more,
      ]),
    );
  }

  void _followLink(PageLink link) {
    if (link.page case final to?) {
      session.goTo(to, y: link.y);
    } else if (link.uri case final address?) {
      widget.onAddress?.call(address);
    }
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
    _taps = again ? _taps + 1 : 1;

    // What waits to be put on a page goes where the click is.
    final placing = session.placing;
    if (placing is PlacingText) {
      await attempt(
        context,
        () => session.putText(page, x, y, words: placing.words),
      );
      return;
    }
    if (placing is PlacingBlock) {
      final near = _blockNear(local);
      await attempt(
        context,
        () => near == null
            ? session.runOnIn(placing, page, x: x, y: y)
            : session.runOnIn(placing, page, line: near.lines.first),
      );
      return;
    }
    if (placing is PlacingAim) {
      // To the head of the line that is pointed at.
      final line = session.modelNow(page)?.lineAt(x, y);
      final to = line == null ? y : math.max(0.0, line.quad.bounds.top - 2);
      await attempt(context, () => placing.put(page, to));
      return;
    }
    if (placing is PlacingNote) {
      // The middle of its icon is where the click is.
      await attempt(context, () => session.putNote(page, x - 10, y - 10));
      return;
    }
    if (placing is PlacingMark) {
      if (again) {
        await attempt(context, () async {
          await session.selectText(page, (x, y), (x, y), unit: 'words');
          if (session.picked is PickedText) await session.mark(placing.kind);
        });
      }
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

    // The grip or the frame of a block: the block as a whole.
    if (_edgeAt(local) case final block?) {
      if (HardwareKeyboard.instance.isShiftPressed) {
        _pickOneMore(block);
      } else {
        await _endTyping();
        if (mounted) session.pick(_asItIs(block));
      }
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

    final comment = _commentUnder(x, y);
    if (comment != null && !(comment.marks && _linkAt(x, y) != null)) {
      await _endTyping();
      if (!mounted) return;
      // Two clicks on a mark are for the word, as anywhere in the text.
      if (!(again && comment.marks)) {
        session.pick(PickedComment(comment));
        return;
      }
    }
    if (session.tool == Tool.read) {
      final link = _linkAt(x, y);
      if (link != null) {
        _followLink(link);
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

    final keys = HardwareKeyboard.instance;
    // While editing a link is words; Ctrl and a click follows it.
    if (commandPressed) {
      if (_linkAt(x, y) case final link?) {
        _followLink(link);
        return;
      }
    }
    if (session.typing case final t?
        when !keys.isAltPressed && _inTyped(t, x, y)) {
      if (_placeAt(t, page, x, y) case final at?) {
        if (keys.isShiftPressed) {
          session.moveCaret(t.base, at);
        } else {
          _caretTo(t, at, word: again);
        }
      }
      return;
    }
    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    final thing = _thingAt(model, x, y);
    if (thing != null && session.info.mayChange) {
      if (keys.isShiftPressed) {
        _pickOneMore(thing);
        return;
      }
      if (keys.isAltPressed && thing is PickedBlock) {
        // Alt: the one line, out of its paragraph.
        await _endTyping();
        if (mounted) session.pick(_alone(thing));
        return;
      }
    }
    // A caret in the text under the click, or else the picture.
    final line = _lineAt(model, x, y);
    if (line != null && line.editable) {
      await _startTyping(line, x, y, word: again);
      return;
    }
    await _endTyping();
    if (!mounted) return;
    session.pick(line != null ? PickedLine(page, line) : thing);
  }

  /// Where a note is while it is dragged.
  Box _carriedBox(Box b) {
    final by = switch ((_dragFrom, _dragTo)) {
      (final from?, final to?) => _straight((to - from) / widget.zoom),
      _ => Offset.zero,
    };
    return Box(
      b.left + by.dx,
      b.top + by.dy,
      b.right + by.dx,
      b.bottom + by.dy,
    );
  }

  /// What comment [c] says, under it or over it, where there is room on the
  /// sheet.
  Widget _cardOf(PageComment c, Size sheet) {
    final at = c.boxes.last;
    final under = at.bottom * widget.zoom + 6 < sheet.height - 90;
    return Positioned(
      left: (c.box.left * widget.zoom).clamp(
        0.0,
        math.max(0.0, sheet.width - 288),
      ),
      top: under ? at.bottom * widget.zoom + 6 : null,
      bottom: under ? null : sheet.height - c.box.top * widget.zoom + 6,
      child: IgnorePointer(child: CommentCard(c)),
    );
  }

  /// The one line of [block] that was pointed at.
  static PickedBlock _alone(PickedBlock block) =>
      PickedBlock(block.page, [block.at], block.at, narrowed: true);

  /// [block] by its lines as they are numbered now: what was being typed may
  /// have moved them.
  PickedBlock _asItIs(PickedBlock block) {
    final model = session.modelNow(page);
    if (model == null) return block;
    final box = block.at.quad.bounds;
    final line = model.lineAt(
      (box.left + box.right) / 2,
      (box.top + box.bottom) / 2,
    );
    return line == null ? block : PickedBlock.of(model, line);
  }

  /// Shift and a click: [thing] is picked with what is picked already, or let
  /// go if it was.
  void _pickOneMore(Picked thing) {
    final had = _held;
    if (had == null) {
      session.pick(thing);
      return;
    }
    final (lines, drawings) = _partsOf(had);
    final (more, others) = _partsOf(thing);
    final gone =
        more.every((l) => lines.any((o) => o.line == l.line)) &&
        others.every((d) => drawings.any((o) => o.drawing == d.drawing));
    session.pick(
      PickedSeveral.of(
        page,
        [
          for (final l in lines)
            if (!more.any((o) => o.line == l.line)) l,
          if (!gone) ...more,
        ],
        [
          for (final d in drawings)
            if (!others.any((o) => o.drawing == d.drawing)) d,
          if (!gone) ...others,
        ],
        session.modelNow(page),
      ),
    );
  }

  static (List<PageLine>, List<PageDrawing>) _partsOf(Picked picked) =>
      switch (picked) {
        PickedBlock(:final lines) => (lines, const []),
        PickedLine(:final line) => ([line], const []),
        PickedDrawing(:final drawing) => (const [], [drawing]),
        PickedSeveral(:final lines, :final drawings) => (lines, drawings),
        _ => (const [], const []),
      };

  /// What a drag from [a] to [b] over the paper goes round: every block and
  /// picture it touches.
  Picked? _within(Offset a, Offset b) {
    final model = session.modelNow(page);
    if (model == null) return null;
    final (ax, ay) = _points(a);
    final (bx, by) = _points(b);
    final area = Rect.fromPoints(Offset(ax, ay), Offset(bx, by));
    bool touched(Box o) =>
        area.overlaps(Rect.fromLTRB(o.left, o.top, o.right, o.bottom));
    return PickedSeveral.of(
      page,
      [
        for (final block in _allBlocks())
          if (touched(block.box)) ...block.lines,
      ],
      [
        for (final d in model.drawings)
          if (d.isImage && touched(d.quad.bounds)) d,
      ],
      model,
    );
  }

  /// How wide a signature is when it is first put on a page, in points.
  static const _signatureWidth = 150.0;

  /// The line at a point. Between two lines of a block it is the nearer one,
  /// unless a picture stands there.
  PageLine? _lineAt(PageModel model, double x, double y) {
    if (model.lineAt(x, y) case final line?) return line;
    if (model.drawings.any((d) => d.isImage && d.quad.contains(x, y))) {
      return null;
    }
    PageLine? best;
    var away = double.infinity;
    for (final block in _allBlocks()) {
      if (!block.box.contains(x, y)) continue;
      for (final line in block.lines) {
        final (across, down) = _outside(line.quad.bounds, x, y);
        final far = down * 1000 + across;
        if (far < away) (best, away) = (line, far);
      }
    }
    return best;
  }

  /// What stands at a point: the block of the line there, or else the
  /// picture.
  Picked? _thingAt(PageModel model, double x, double y) {
    final line = _lineAt(model, x, y);
    if (line != null) return PickedBlock.of(model, line);
    final drawing = model.drawingAt(x, y);
    return drawing == null ? null : PickedDrawing(page, drawing);
  }

  /// The picked thing of this page, if the point is on it.
  bool _onPicked(double x, double y) => switch (session.picked) {
    PickedLine(page: final p, :final line) =>
      p == page && line.quad.contains(x, y),
    PickedBlock(page: final p, :final box) => p == page && box.contains(x, y),
    PickedSeveral(page: final p, :final lines, :final drawings) =>
      p == page &&
          (lines.any((l) => l.quad.contains(x, y)) ||
              drawings.any((d) => d.quad.contains(x, y))),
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

  /// A drag begins: the pointer shows what it does until the hand lets go.
  void _dragBegins(Offset local) {
    _dropped = false;
    _dragStart(local);
    final hold = PointerHold.of(context);
    if (_corner case final corner?) {
      hold?.take(Pointers.resize(_corners[corner]));
    } else if (_grip case final grip?) {
      hold?.take(Pointers.resize(grip.edge));
    } else if (_moving || _carried != null) {
      hold?.take(Pointers.moving);
    } else if (_drawingWidth) {
      hold?.take(Pointers.place);
    } else if (_selecting ||
        session.placing is PlacingMark ||
        (session.placing == null && session.tool == Tool.read)) {
      hold?.take(Pointers.words);
      return;
    } else {
      hold?.take(session.placing == null ? Pointers.arrow : Pointers.place);
    }
    session.stopDrag = _stopDrag;
  }

  static const _corners = [
    FrameEdge.topLeft,
    FrameEdge.topRight,
    FrameEdge.bottomRight,
    FrameEdge.bottomLeft,
  ];

  /// Escape while something is dragged: it goes back to where it was, and the
  /// hand holds nothing until it is let go.
  void _stopDrag() {
    session.stopDrag = null;
    _dropped = true;
    _scroller?.stopAutoScroll();
    final sizing = _grip != null;
    setState(_forgetDrag);
    if (sizing) {
      unawaited(session.endShaping(keep: false).catchError((_) => null));
    }
  }

  void _forgetDrag() {
    _dragFrom = _dragTo = _handAt = null;
    _corner = null;
    _sized = null;
    _grip = null;
    _gripped = null;
    _carried = null;
    _moving = _circling = _drawingWidth = _selecting = false;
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
      _drawingWidth =
          session.placing is PlacingText || session.placing is PlacingBlock;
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
    _circling = false;
    if (_commentUnder(x, y) case final note?
        when note.kind == 'note' && note.mayChange && session.info.mayComment) {
      setState(() => _carried = note);
      return;
    }
    if (session.tool == Tool.read) {
      setState(() {});
      return;
    }
    // The grip or the frame of a block takes all of it along, and so does
    // what is picked already, wherever it is taken hold of.
    if (_edgeAt(local) case final block?) {
      if (!_onPicked(x, y) && !_sameBlock(session.picked, block)) {
        unawaited(_endTyping());
        session.pick(block);
      }
      setState(() => _moving = true);
      return;
    }
    final keys = HardwareKeyboard.instance;
    final mayChange = session.info.mayChange;
    if (mayChange && !keys.isAltPressed && _held != null && _onPicked(x, y)) {
      setState(() => _moving = true);
      return;
    }
    final model = session.modelNow(page);
    final under = model == null ? null : _lineAt(model, x, y);
    final typing = session.typing;
    final inTyped = typing != null && _inTyped(typing, x, y);
    if (!keys.isAltPressed && (inTyped || (under != null && under.editable))) {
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
    // A drag that starts on something else picks it up, picked before or not.
    final thing = model == null ? null : _thingAt(model, x, y);
    if (thing == null) {
      _circling = mayChange && model != null;
    } else {
      unawaited(_endTyping());
      session.pick(thing is PickedBlock ? _alone(thing) : thing);
      _moving = mayChange;
    }
    setState(() {});
  }

  /// Whether [picked] is [block], or a line of it with others.
  static bool _sameBlock(Picked? picked, PickedBlock block) => switch (picked) {
    PickedBlock(:final page, :final lines, narrowed: false) ||
    PickedSeveral(:final page, :final lines) =>
      page == block.page &&
          block.lines.every((l) => lines.any((o) => o.line == l.line)),
    _ => false,
  };

  // A drag past the edge of the window turns the pages under it.
  EdgeDraggingAutoScroller? _scroller;
  Offset? _handAt;

  void _dragOver(Offset local) {
    if (_dropped) return;
    final box = context.findRenderObject() as RenderBox?;
    final scrollable = Scrollable.maybeOf(context);
    if (box == null || scrollable == null) return _dragUpdate(local);
    _handAt = box.localToGlobal(local);
    _dragUpdate(local);
    if (!_selecting && !_moving && !_circling && _dragFrom == null) return;
    final scroller = _scroller ??= EdgeDraggingAutoScroller(
      scrollable,
      velocityScalar: 20,
      onScrollViewScrolled: _pagesTurned,
    );
    scroller.startAutoScrollIfNecessary(
      Rect.fromCenter(center: _handAt!, width: 12, height: 12),
    );
  }

  /// The pages went on under a hand that stays where it is.
  void _pagesTurned() {
    final at = _handAt;
    final box = mounted ? context.findRenderObject() as RenderBox? : null;
    if (at == null || box == null || !box.attached) return;
    _dragUpdate(box.globalToLocal(at));
    _scroller?.startAutoScrollIfNecessary(
      Rect.fromCenter(center: at, width: 12, height: 12),
    );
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
    if (_carried != null) {
      setState(() {});
      return;
    }
    if ((session.tool == Tool.read || session.placing is PlacingMark) &&
        _dragFrom != null) {
      unawaited(
        session
            .selectText(page, _points(_dragFrom!), _points(local))
            .catchError((_) {}),
      );
    }
    setState(() {});
  }

  Future<void> _dragEnd() async {
    _scroller?.stopAutoScroll();
    _scroller = null;
    // On the next page or beside it the mouse is no longer over this one.
    if (_hoverAt != null && _handAt != null) _hoverAt = _handAt;
    _handAt = null;
    if (session.stopDrag == _stopDrag) session.stopDrag = null;
    _rehover();
    if (_dropped) {
      _dropped = false;
      setState(_forgetDrag);
      return;
    }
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
      await _endShaping();
      return;
    }
    final from = _dragFrom, to = _dragTo;
    if (_carried case final note?) {
      final by = from == null || to == null
          ? Offset.zero
          : _straight((to - from) / widget.zoom);
      setState(() {
        _carried = null;
        _dragFrom = _dragTo = null;
      });
      if (by.distance < 1) return;
      await attempt(
        context,
        () => session.changeComment(
          note,
          at: (note.box.left + by.dx, note.box.top + by.dy),
        ),
      );
      return;
    }
    if (session.placing case PlacingMark(:final kind)) {
      setState(() => _dragFrom = _dragTo = null);
      // The selection under the last bit of the drag may still be on its way.
      await attempt(context, () => session.markDragged(kind));
      return;
    }
    final moving = _moving;
    final sized = _sized, drewWidth = _drawingWidth;
    final circled = _circling;
    _dragFrom = _dragTo = null;
    _moving = false;
    _circling = false;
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
      if (session.placing case final PlacingBlock placing) {
        if (width < 24) return _tap(to);
        await attempt(
          context,
          () => session.runOnIn(
            placing,
            page,
            x: math.min(ax, bx),
            y: math.min(ay, by),
            width: width,
            height: (by - ay).abs(),
          ),
        );
        return;
      }
      final words = switch (session.placing) {
        PlacingText(:final words) => words,
        _ => '',
      };
      await attempt(
        context,
        () => session.putText(
          page,
          ax < bx ? ax : bx,
          ay < by ? ay : by,
          // A short drag is a click with a shaky hand: one line.
          width: width < 24 ? null : width,
          words: words,
        ),
      );
      return;
    }
    if (from == null || to == null) return;
    if (circled) {
      await _endTyping();
      if (mounted) session.pick(_within(from, to));
      return;
    }
    final picked = session.picked;
    if (!moving || picked == null) return;
    final raw = (to - from) / widget.zoom;
    if (raw.dx.abs() < 0.5 && raw.dy.abs() < 0.5) return;
    final (by, _) = _alignedBy(picked, raw);
    if (by.distance < 0.05) return;
    await _moveBy(picked, by.dx, by.dy);
  }

  // -----------------------------------------------------------------
  // The mouse pointer.

  void _hovers(PointerEvent event) {
    _hoverAt = event.position;
    _pointerAt(event.localPosition);
    if (session.tool != Tool.read ||
        session.placing != null ||
        session.modelNow(page) != null) {
      return;
    }
    // Where words stand on the page is read once the mouse stays on it.
    _resting ??= Timer(const Duration(milliseconds: 120), () {
      _resting = null;
      if (!mounted || _hoverAt == null || session.disposed) return;
      if (session.modelNow(page) != null) return;
      unawaited(session.model(page).then((_) => _rehover(), onError: (_) {}));
    });
  }

  bool _rehovers = false;

  /// Looks again at what is under a mouse that has not moved: the page did, or
  /// what stands on it, or a key is held now.
  void _rehover() {
    if (_hoverAt == null || _rehovers || !mounted) return;
    _rehovers = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _rehovers = false;
        final at = _hoverAt;
        final box = mounted ? context.findRenderObject() as RenderBox? : null;
        if (at == null || box == null || !box.attached || !box.hasSize) return;
        _pointerAt(box.globalToLocal(at));
      })
      ..scheduleFrame();
  }

  /// The pointer for a point of this sheet: what a click or a drag that
  /// starts there does.
  MouseCursor _pointerFor(Offset local) {
    final (x, y) = _points(local);
    final model = session.modelNow(page);
    switch (session.placing) {
      case null:
        break;
      case PlacingMark():
        return _wordsNear(x, y) ? Pointers.words : Pointers.arrow;
      case PlacingBlock(:final from):
        // The text of a block runs on ahead, and not too far.
        return page < from.page || page > from.page + _farthestOn
            ? Pointers.no
            : Pointers.place;
      default:
        return Pointers.place;
    }
    if (_cornerAt(local) case final corner?) {
      return Pointers.resize(_corners[corner]);
    }
    if (_gripAt(local) case final grip?) return Pointers.resize(grip.edge);
    final info = session.info;
    final comment = _commentUnder(x, y);
    if (comment != null &&
        comment.kind == 'note' &&
        comment.mayChange &&
        info.mayComment) {
      return Pointers.movable;
    }
    final editing = session.tool == Tool.edit;
    if (editing && _edgeAt(local) != null) return Pointers.movable;
    if (_suggestionAt(x, y) != null && widget.onSuggestion != null) {
      return Pointers.arrow;
    }
    if (_fieldAt(x, y) case final field?) {
      return field.type == 'text' && info.mayFill
          ? Pointers.words
          : Pointers.arrow;
    }
    final link = _linkAt(x, y);
    if (comment != null && !(comment.marks && link != null)) {
      return Pointers.arrow;
    }
    if (!editing) {
      return link != null
          ? Pointers.link
          : _wordsNear(x, y)
          ? Pointers.words
          : Pointers.arrow;
    }
    if (link != null && commandPressed) return Pointers.link;
    if (!info.mayChange) return Pointers.arrow;
    final alt = HardwareKeyboard.instance.isAltPressed;
    if (!alt && _held != null && _onPicked(x, y)) return Pointers.movable;
    if (session.typing case final t? when !alt && _inTyped(t, x, y)) {
      return Pointers.words;
    }
    final line = model == null ? null : _lineAt(model, x, y);
    if (line != null) {
      return line.editable && !alt ? Pointers.words : Pointers.movable;
    }
    return model?.drawingAt(x, y) == null ? Pointers.arrow : Pointers.movable;
  }

  /// How many pages on the text of a block may run on at most (the engine
  /// looks no farther).
  static const _farthestOn = 6;

  /// Whether a drag from a point selects words: on a block of text or close
  /// to it, or on a drawing, which may have words in it. Before the page is
  /// read it may be anywhere.
  bool _wordsNear(double x, double y) {
    final model = session.modelNow(page);
    if (model == null) return true;
    const near = 5.0;
    return _allBlocks().any((b) {
          final (across, down) = _outside(b.box, x, y);
          return across <= near && down <= near;
        }) ||
        model.drawings.any((d) => !d.isImage && d.quad.contains(x, y));
  }

  void _pointerAt(Offset local) {
    final (x, y) = _points(local);
    final pointer = _pointerFor(local);
    Object? hover;
    if (session.placing == null && session.tool == Tool.edit) {
      final model = session.modelNow(page);
      final line = model?.lineAt(x, y);
      final typing = session.typing;
      // Text that can be typed in shows the text pointer and no frame.
      final text =
          (line != null && line.editable) ||
          (typing != null && _inTyped(typing, x, y));
      hover = text ? null : (line ?? model?.drawingAt(x, y));
    }
    final block = _blockNear(local);
    final comment = session.placing == null && _dragFrom == null
        ? _commentAt(x, y)
        : null;
    if (!identical(hover, _hover) ||
        !identical(comment, _overComment) ||
        pointer != _pointer ||
        !identical(block?.lines.firstOrNull, _overBlock?.lines.firstOrNull)) {
      setState(() {
        _hover = hover;
        _overComment = comment;
        _pointer = pointer;
        _overBlock = block;
      });
    }
  }

  void _hoverEnds() {
    _hoverAt = null;
    _resting?.cancel();
    _resting = null;
    if (_hover == null && _overComment == null && _overBlock == null) return;
    setState(() {
      _hover = null;
      _overComment = null;
      _overBlock = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final (w, h) = session.info.sizes[page];
    final size = Size(w * widget.zoom, h * widget.zoom);
    _wantImage(MediaQuery.devicePixelRatioOf(context));
    final image = widget.images.now(page);
    final picked = session.picked;
    // How far what is picked is from where it stands, under the hand or by
    // the arrow keys, and what it lines up with there.
    final (drag, guides) = switch ((_dragFrom, _dragTo, picked)) {
      (final from?, final to?, final held?) when _moving => _alignedBy(
        held,
        (to - from) / widget.zoom,
      ),
      _ when _nudged != null && !_nudgeSizes => (
        _nudgedBy,
        const <(Offset, Offset)>[],
      ),
      _ => (Offset.zero, const <(Offset, Offset)>[]),
    };
    final hoverQuads = <Quad>[
      if (_hover case final PageDrawing drawing) drawing.quad,
      if (_hover case final PageLine line) line.quad,
    ];
    final pickedQuads = switch (picked) {
      PickedLine(page: final p, :final line) when p == page => [line.quad],
      PickedBlock(page: final p, :final lines) when p == page => [
        for (final l in lines) l.quad,
      ],
      PickedSeveral(page: final p, :final lines, :final drawings)
          when p == page =>
        [for (final l in lines) l.quad, for (final d in drawings) d.quad],
      PickedDrawing(page: final p, :final drawing) when p == page => [
        drawing.quad,
      ],
      _ => const <Quad>[],
    };
    Box? widthBox;
    if ((_drawingWidth || _circling) && _dragFrom != null && _dragTo != null) {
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
    ) when shaping == null && !_moving && _nudged == null) {
      final around = frame = _frameOf(para.parts[part].box);
      grips = [for (final g in _gripsOf(para, part)) g.on(around)];
    }
    final outlines = [
      if (session.placing case PlacingBlock(:final from) when from.page == page)
        _frameOf(from.box),
      if (_inHand case final para? when !_moving)
        for (final (k, p) in para.parts.indexed)
          if (p.page == page && !(frame != null && k == block?.$2))
            _frameOf(p.box),
    ];
    if (drag != Offset.zero && picked != null) {
      // One frame round what is moved, not a box for each line.
      frame = _frameOf(_boxOf(picked)).shift(drag * widget.zoom);
      grips = const [];
    }
    // From the foot of each linked block to the head of the one its text runs
    // on in; the last bit of the way where that one is on another page.
    final runs = <(Offset, Offset)>[];
    if (_linkedInHand case final para? when !_moving && drag == Offset.zero) {
      for (final (k, p) in para.parts.indexed) {
        if (!p.linked) continue;
        final before = para.parts[k - 1];
        final foot = _frameOf(before.box).bottomRight,
            head = _frameOf(p.box).topLeft;
        if (before.page == page && p.page == page) {
          runs.add((foot, head));
        } else if (before.page == page) {
          runs.add((foot, foot + const Offset(22, 12)));
        } else if (p.page == page) {
          runs.add((head - const Offset(22, 12), head));
        }
      }
    }
    // The block under the pointer, and the grip to take hold of a block by.
    Rect? around;
    if (_overBlock case final over?
        when _dragFrom == null && shaping == null && _nudged == null) {
      final r = _frameOf(over.box);
      // Not twice round the block in hand.
      if (frame == null || !frame.inflate(4).contains(r.center)) around = r;
    }
    final handles = [
      if (_dragFrom == null && _nudged == null && shaping == null)
        for (final r in [?frame, ?around]) ?_handleOf(r),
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
            color: widget.images.dark ? nightSheet : context.sheet,
            boxShadow: const [
              BoxShadow(
                color: sheetShadow,
                blurRadius: 14,
                offset: Offset(0, 3),
              ),
            ],
          ),
          child: MouseRegion(
            cursor: _pointer,
            onEnter: _hovers,
            onHover: _hovers,
            onExit: (_) => _hoverEnds(),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onTapUp: (d) => _tap(d.localPosition),
              onSecondaryTapUp: (d) =>
                  _menuAt(d.localPosition, d.globalPosition),
              onPanStart: (d) => _dragBegins(d.localPosition),
              onPanUpdate: (d) => _dragOver(d.localPosition),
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
                      selection: picked is PickedText
                          ? picked.on(page)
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
                      runs: runs,
                      around: around,
                      handles: handles,
                      guides: guides,
                      image: image?.image,
                      pickedField: picked is PickedField && picked.page == page
                          ? picked.field.box
                          : null,
                      drag: drag,
                      links: session.tool == Tool.edit
                          ? [for (final l in session.linksNow(page)) ...l.boxes]
                          : const [],
                      hover: hoverQuads,
                      dark: widget.images.dark,
                      paper: widget.images.dark ? nightSheet : context.sheet,
                      fields: [
                        for (final f in session.fieldsNow(page))
                          if (f.fillable) f.box,
                      ],
                      suggested: [
                        for (final s in session.waiting)
                          if (s.page == page) ...session.marksOf(s),
                      ],
                      reviewed: [
                        for (final s in session.waiting)
                          if (s.page == page && s.id == widget.reviewing)
                            ...session.marksOf(s),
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
                      comments: [
                        if (picked is PickedComment && picked.page == page)
                          for (final b in picked.comment.boxes)
                            _carried == null ? b : _carriedBox(b),
                        if (_carried case final note?
                            when picked is! PickedComment)
                          _carriedBox(note.box),
                      ],
                      bookmarks: [
                        for (final m in session.bookmarks)
                          if (m.page == page) m.y,
                      ],
                      ink: context.accent,
                      frameColor:
                          (session.typing?.trouble ?? shaping?.trouble) == null
                          ? context.accent
                          : context.warn,
                    ),
                  ),
                  if (_overComment case final c?
                      when c.text.trim().isNotEmpty && picked is! PickedComment)
                    _cardOf(c, size),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// What can be done about the block that the text of [block] runs on in.
/// [pick]: it is not the one in hand yet.
List<MenuFlyoutItem> runOnItems(
  BuildContext context,
  DocSession session,
  PickedBlock block, {
  bool pick = false,
}) {
  final para = block.para;
  final after = (para?.blockAfter(block.part) ?? -1) >= 0,
      before = (para?.blockBefore(block.part) ?? -1) >= 0;
  void run(Future<void> Function() act) {
    if (pick) session.pick(block);
    unawaited(attempt(context, act));
  }

  return [
    if (!after)
      MenuFlyoutItem(
        key: const ValueKey('run-on'),
        leading: const Icon(AppIcons.run_on, size: 16),
        text: const Text('Continue in another block…'),
        onPressed: () => session.placing = PlacingBlock(block),
      ),
    if (after) ...[
      MenuFlyoutItem(
        key: const ValueKey('run-on-show'),
        leading: const Icon(AppIcons.run_on, size: 16),
        text: const Text('Go to the block it continues in'),
        onPressed: () => run(() => session.pickLinked(next: true)),
      ),
      MenuFlyoutItem(
        key: const ValueKey('run-on-part'),
        leading: const Icon(AppIcons.link_off, size: 16),
        text: const Text('Stop continuing there'),
        onPressed: () => run(() => session.partPicked(next: true)),
      ),
    ],
    if (before) ...[
      MenuFlyoutItem(
        key: const ValueKey('run-from-show'),
        leading: const Icon(AppIcons.back, size: 16),
        text: const Text('Go to the block it comes from'),
        onPressed: () => run(() => session.pickLinked(next: false)),
      ),
      MenuFlyoutItem(
        key: const ValueKey('run-from-part'),
        leading: const Icon(AppIcons.link_off, size: 16),
        text: const Text('Part it from the block before'),
        onPressed: () => run(() => session.partPicked(next: false)),
      ),
    ],
  ];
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

  /// The way the text takes from one linked block to the next, in this
  /// sheet's own pixels.
  final List<(Offset, Offset)> runs;

  /// The frame round the block the pointer is over, and the grips blocks are
  /// taken hold of by.
  final Rect? around;
  final List<Rect> handles;

  /// What a moved thing lines up with, in points.
  final List<(Offset, Offset)> guides;

  /// The page as it is drawn: what is moved is shown where it would go.
  final ui.Image? image;
  final Box? pickedField;
  final Offset drag;
  final List<Box> fields, suggested, reviewed, links;

  /// The lines of the comment that is picked, or where a note is dragged to.
  final List<Box> comments;

  /// The heights that are bookmarked; null for the page as a whole.
  final List<double?> bookmarks;

  /// Whether the page is drawn on dark paper: what is laid over its words has
  /// to be lighter than it then, and not darker.
  final bool dark;
  final Color paper,
      hitColor,
      hitNow,
      selectionColor,
      accent,
      accentSoft,
      agent,
      agentSoft,
      ink,
      frameColor;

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
    required this.runs,
    required this.around,
    required this.handles,
    required this.guides,
    required this.image,
    required this.dark,
    required this.paper,
    required this.pickedField,
    required this.drag,
    required this.hover,
    required this.fields,
    required this.links,
    required this.suggested,
    required this.reviewed,
    required this.hitColor,
    required this.hitNow,
    required this.selectionColor,
    required this.accent,
    required this.accentSoft,
    required this.agent,
    required this.agentSoft,
    required this.typedSelection,
    required this.caret,
    required this.comments,
    required this.bookmarks,
    required this.ink,
    required this.frameColor,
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
    // Links, while they are words to edit: a rule of dots under each line.
    for (final b in links) {
      final r = _rect(b);
      for (var x = r.left + 1; x < r.right; x += 4) {
        canvas.drawRect(
          Rect.fromLTWH(x, r.bottom, 2, 1.2),
          fill..color = accent.withValues(alpha: .7),
        );
      }
    }
    // What was found: laid over the paper and not the ink, so the words stay
    // readable under it.
    final over = dark ? BlendMode.screen : BlendMode.multiply;
    final selected = dark
        ? selectionColor.withValues(alpha: .45)
        : selectionColor;
    for (final (hit, now) in hits) {
      for (final q in hit.quads) {
        canvas.drawPath(
          _path(q),
          fill
            ..color = now ? hitNow.withValues(alpha: .38) : hitColor
            ..blendMode = over,
        );
      }
    }
    for (final q in selection) {
      canvas.drawPath(
        _path(q),
        fill
          ..color = selected
          ..blendMode = over,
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
          ..blendMode = over,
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
    // The one that is decided now has a line all round it.
    for (final b in reviewed) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(_rect(b, 4), const Radius.circular(4)),
        line
          ..color = agent
          ..strokeWidth = 1.5,
      );
    }
    for (final q in hover) {
      if (picked.any((p) => identical(p, q))) continue;
      canvas.drawPath(
        _path(q),
        line
          ..color = accent.withValues(alpha: .45)
          ..strokeWidth = 1,
      );
    }
    if (drag != Offset.zero && image != null) {
      // The words themselves go with the hand; where they stood they fade.
      final scale = image!.width / size.width;
      for (final q in picked) {
        canvas.drawPath(_path(q), fill..color = paper.withValues(alpha: .7));
      }
      for (final q in picked) {
        final from = _rect(q.bounds, 1);
        canvas.drawImageRect(
          image!,
          Rect.fromLTRB(
            from.left * scale,
            from.top * scale,
            from.right * scale,
            from.bottom * scale,
          ),
          from.shift(drag * zoom),
          Paint()
            ..blendMode = dark ? BlendMode.lighten : BlendMode.multiply
            ..filterQuality = FilterQuality.medium,
        );
      }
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
    for (final (from, to) in runs) {
      canvas.drawLine(
        from,
        to,
        line
          ..color = accent.withValues(alpha: .6)
          ..strokeWidth = 1.2,
      );
      canvas.drawCircle(from, 3, fill..color = accent);
      // The head of an arrow, its point where the text goes on.
      final way = to - from;
      if (way.distance < 1) continue;
      final along = way / way.distance * 8,
          side = Offset(-along.dy, along.dx) / 2;
      canvas.drawPath(
        Path()..addPolygon([to, to - along + side, to - along - side], true),
        fill..color = accent,
      );
    }
    if (around case final r?) {
      canvas.drawRect(
        r,
        line
          ..color = accent.withValues(alpha: .4)
          ..strokeWidth = 1,
      );
    }
    for (final r in handles) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, const Radius.circular(3)),
        fill..color = accentSoft,
      );
      for (var i = 0; i < 6; i++) {
        canvas.drawCircle(
          r.center + Offset(i.isEven ? -2.5 : 2.5, (i ~/ 2 - 1) * 4.5),
          1.2,
          fill..color = accent,
        );
      }
    }
    for (final (from, to) in guides) {
      canvas.drawLine(
        from * zoom,
        to * zoom,
        line
          ..color = accent
          ..strokeWidth = 1,
      );
    }
    if (frame case final r?) {
      canvas.drawRect(
        r,
        line
          ..color = frameColor.withValues(alpha: .7)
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
    for (final b in comments) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(_rect(b, 2), const Radius.circular(3)),
        line
          ..color = accent
          ..strokeWidth = 1.5,
      );
    }
    // A ribbon at the edge of the sheet for each bookmark.
    for (final y in bookmarks) {
      final top = y == null ? 0.0 : y * zoom, right = size.width - 14;
      canvas.drawPath(
        Path()..addPolygon([
          Offset(right - 12, top),
          Offset(right, top),
          Offset(right, top + 20),
          Offset(right - 6, top + 15),
          Offset(right - 12, top + 20),
        ], true),
        fill..color = accent.withValues(alpha: .8),
      );
    }
    for (final q in typedSelection) {
      canvas.drawPath(
        Path()..addPolygon(q, true),
        fill
          ..color = selected
          ..blendMode = over,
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
        color: widget.images.dark ? nightSheet : context.sheet,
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
