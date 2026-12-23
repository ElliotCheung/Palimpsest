import 'dart:async';
import 'dart:ui' as ui;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:galley_core/galley_core.dart';
import 'package:paper_clay/tokens.dart';

import '../session.dart';
import 'dialogs.dart';
import 'page_images.dart';
import 'theme.dart';

/// One page of the document on its sheet of paper: the page as the engine
/// drew it, and over it what was found, what is selected or picked, and
/// what an assistant suggests. Clicks and drags mean what the tool in hand
/// says ([Tool]).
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

  const PageSheet({
    super.key,
    required this.session,
    required this.images,
    required this.page,
    required this.zoom,
    this.onAddress,
    this.onSuggestion,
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

  // A drag: text being selected, or the picked thing being moved.
  Offset? _dragFrom, _dragTo;
  bool _moving = false;

  // The last click, to tell a double click.
  DateTime? _lastTapAt;
  Offset? _lastTapPoint;

  @override
  void initState() {
    super.initState();
    session.addListener(_sessionChanged);
    widget.images.watch(page).addListener(_redraw);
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
    session.removeListener(_sessionChanged);
    widget.images.watch(page).removeListener(_redraw);
    super.dispose();
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  void _sessionChanged() {
    if (!mounted) return;
    _read();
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

    // Editing: the line under the click, or else the picture.
    final model = session.modelNow(page) ?? await session.model(page);
    if (!mounted) return;
    final line = model.lineAt(x, y);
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
    if (session.tool == Tool.edit) {
      final model = session.modelNow(page);
      hover = model?.lineAt(x, y) ?? model?.drawingAt(x, y);
      action = action || hover != null;
    }
    if (!identical(hover, _hover) || action != _overAction) {
      setState(() {
        _hover = hover;
        _overAction = action;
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
              : session.tool == Tool.read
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
      agentSoft;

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
