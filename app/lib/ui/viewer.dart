import 'dart:async';
import 'dart:math' as math;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import '../agent/doing.dart';
import '../host.dart';
import '../session.dart';
import '../view_state.dart';
import 'assistant.dart' show AssistantOnPage, AssistantTag;
import 'doc_page.dart' show DocActions;
import 'keys.dart';
import 'page_images.dart';
import 'page_sheet.dart';
import 'theme.dart';
import 'typing_field.dart';

/// The pages of the open file, one under the other, as large as the window
/// lets them be or as the person set. The field that takes the keys while
/// text is typed on them belongs to all of them together: a paragraph may
/// go on from one page to the next.
class DocViewer extends StatefulWidget {
  final DocSession session;
  final PageImages images;
  final ViewState view;

  /// What the menus over the pages offer.
  final DocActions? actions;
  final ValueChanged<String>? onAddress;
  final ValueChanged<Suggestion>? onSuggestion;

  /// The suggestion that is gone through now, by its id: its place stands out.
  final String? reviewing;

  /// What the assistant is on now.
  final ValueListenable<AgentDoing?>? doing;
  final void Function(Typing typed, bool kept)? onTyped;
  final ValueChanged<PickedDrawing>? onSavePicture;

  /// A link is to be changed; one is to be put on what is selected (Ctrl K).
  final void Function(int page, PageLink link)? onLink;
  final VoidCallback? onAddLink;

  /// Undo and Redo by their keys, while text is typed.
  final VoidCallback? onUndo, onRedo;
  const DocViewer({
    super.key,
    required this.session,
    required this.images,
    required this.view,
    this.actions,
    this.onAddress,
    this.onSuggestion,
    this.reviewing,
    this.doing,
    this.onTyped,
    this.onSavePicture,
    this.onLink,
    this.onAddLink,
    this.onUndo,
    this.onRedo,
  });

  /// Room round the pages, and between them.
  static const margin = 24.0, gap = PageSheet.gap;

  @override
  State<DocViewer> createState() => _DocViewerState();
}

class _DocViewerState extends State<DocViewer> {
  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  double _zoom = 1;
  double _viewport = 0, _width = 0;

  /// What controls that float over the pages cover of them, on each side.
  EdgeInsets _covered = EdgeInsets.zero;
  List<double> _tops = const [];
  Caret? _caret;

  DocSession get session => widget.session;

  @override
  void initState() {
    super.initState();
    _vertical.addListener(_scrolled);
    _listen(session);
    widget.view.go = _go;
    widget.view.pageAt = _placeAt;
  }

  void _listen(DocSession session) {
    session.jump.addListener(_jump);
    session.look.addListener(_look);
    session.addListener(_followCaret);
    session.caretMoves.addListener(_followCaret);
  }

  void _unlisten(DocSession session) {
    session.jump.removeListener(_jump);
    session.look.removeListener(_look);
    session.removeListener(_followCaret);
    session.caretMoves.removeListener(_followCaret);
  }

  @override
  void didUpdateWidget(DocViewer old) {
    super.didUpdateWidget(old);
    if (old.session != session) {
      _unlisten(old.session);
      _listen(session);
    }
  }

  @override
  void dispose() {
    _unlisten(session);
    if (widget.view.go == _go) widget.view.go = null;
    if (widget.view.pageAt == _placeAt) widget.view.pageAt = null;
    _settles?.cancel();
    // The pictures outlive the viewer, as when all files are shown meanwhile.
    widget.images.held = false;
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  double get _widest =>
      session.info.sizes.fold(1.0, (w, s) => math.max(w, s.$1));

  double get _tallest =>
      session.info.sizes.fold(1.0, (h, s) => math.max(h, s.$2));

  /// Where each page starts, for the zoom in use.
  void _layOut(double zoom) {
    var y = _covered.top + DocViewer.margin;
    _tops = [
      for (final (_, h) in session.info.sizes)
        (() {
          final top = y;
          y += h * zoom + DocViewer.gap;
          return top;
        })(),
    ];
  }

  int _pageAt(double offset) {
    var lo = 0, hi = _tops.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_tops[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }

  void _scrolled() {
    if (_tops.isEmpty || !_vertical.hasClients) return;
    final seen = _viewport - _covered.vertical;
    session.page = _pageAt(_vertical.offset + _covered.top + seen * 0.35);
    _sayPlace();
  }

  /// The place at the head of the window, as a jump to it would put it there.
  void _sayPlace() {
    final head = _vertical.offset + _covered.top;
    final at = head + 60;
    final page = _pageAt(at);
    session.place.value = (
      page: page,
      y: ((at - _tops[page]) / _zoom).clamp(0.0, session.info.sizes[page].$2),
      top: _tops[page] >= head,
    );
  }

  void _jump() {
    final to = session.jump.value;
    if (to == null) return;
    void go() {
      if (!mounted || !_vertical.hasClients || to.page >= _tops.length) return;
      final target =
          _tops[to.page] +
          (to.y ?? 0) * _zoom -
          (to.y == null ? 8 : 60) -
          _covered.top;
      _vertical.jumpTo(target.clamp(0.0, _vertical.position.maxScrollExtent));
    }

    if (_vertical.hasClients) {
      go();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => go());
    }
  }

  /// The page at the head of the window.
  int get _headPage => _pageAt(_vertical.offset + _covered.top + DocViewer.gap);

  /// One step through the pages, as a key asks for it.
  void _go(Go go) {
    if (!_vertical.hasClients || _tops.isEmpty) return;
    const line = 48.0;
    final seen = _viewport - _covered.vertical;
    // A line or two of the last screen stays in view, to read on from.
    final screen = math.max(line, seen - line);
    // Beside the page there is nothing to see: the keys turn pages then.
    final wide =
        _horizontal.hasClients && _horizontal.position.maxScrollExtent > 0;
    switch (go) {
      case Go.up:
        _by(_vertical, -line);
      case Go.down:
        _by(_vertical, line);
      case Go.left when wide:
        _by(_horizontal, -line);
      case Go.right when wide:
        _by(_horizontal, line);
      case Go.screenBack:
        _by(_vertical, -screen);
      case Go.screenOn:
        _by(_vertical, screen);
      case Go.left || Go.pageBack:
        _toHead(_headPage - 1);
      case Go.right || Go.pageOn:
        _toHead(_headPage + 1);
      case Go.first:
        _to(_vertical, 0);
      case Go.last:
        _to(_vertical, _vertical.position.maxScrollExtent);
    }
  }

  static void _by(ScrollController scroll, double by) =>
      _to(scroll, scroll.offset + by);

  static void _to(ScrollController scroll, double to) =>
      scroll.jumpTo(to.clamp(0.0, scroll.position.maxScrollExtent));

  /// Puts the head of [page] at the head of the window.
  void _toHead(int page) =>
      _to(_vertical, _tops[page.clamp(0, _tops.length - 1)] - 8 - _covered.top);

  /// Brings a box of a page into view, if it is not.
  void _look() {
    final at = session.look.value;
    if (at == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || at.page >= _tops.length || !_vertical.hasClients) return;
      final top = _tops[at.page] - _vertical.offset - _covered.top;
      _reveal(
        _vertical,
        top + at.box.top * _zoom,
        top + at.box.bottom * _zoom,
        _covered.vertical,
      );
    });
  }

  /// Where the left edge of [page] is in the part of the window that shows the
  /// pages, while they are not scrolled across.
  double _leftOf(int page) =>
      _covered.left +
      (_width - _covered.horizontal - session.info.sizes[page].$1 * _zoom) / 2;

  (int, double, double)? _placeAt(Offset global) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !_vertical.hasClients || _tops.isEmpty) {
      return null;
    }
    final at = box.globalToLocal(global);
    if (!box.size.contains(at)) return null;
    final page = _pageAt(at.dy + _vertical.offset);
    final (w, h) = session.info.sizes[page];
    final x =
        (at.dx +
            (_horizontal.hasClients ? _horizontal.offset : 0) -
            _leftOf(page)) /
        _zoom;
    final y = (at.dy + _vertical.offset - _tops[page]) / _zoom;
    return x < 0 || y < 0 || x > w || y > h ? null : (page, x, y);
  }

  /// Where [caret] is in the part of the window that shows the pages.
  Rect _caretBox(Caret caret) {
    final (page, (x0, y0, x1, y1)) = caret;
    final sheet = Offset(
      _leftOf(page) - (_horizontal.hasClients ? _horizontal.offset : 0),
      _tops[page] - (_vertical.hasClients ? _vertical.offset : 0),
    );
    final foot = Offset(x0, y0) * _zoom, head = Offset(x1, y1) * _zoom;
    return Rect.fromCenter(
      center: sheet + (foot + head) / 2,
      width: 24,
      height: math.max(4, (foot - head).distance),
    );
  }

  /// The view follows the caret: its words move when they are set anew, also
  /// to the next page.
  void _followCaret() {
    final caret = session.caret;
    if (caret == _caret) return;
    final started = _caret == null;
    _caret = caret;
    // Where the typing starts was clicked, so it is in view.
    if (caret == null || started) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _caret != caret || caret.$1 >= _tops.length) return;
      final box = _caretBox(caret);
      _reveal(
        _vertical,
        box.top - _covered.top,
        box.bottom - _covered.top,
        _covered.vertical,
      );
      _reveal(
        _horizontal,
        box.left - _covered.left,
        box.right - _covered.left,
        _covered.horizontal,
      );
    });
  }

  /// Scrolls as little as brings what is from [from] to [to] into view, of
  /// which [covered] is not seen.
  void _reveal(
    ScrollController scroll,
    double from,
    double to,
    double covered,
  ) {
    if (!scroll.hasClients) return;
    const clear = 8.0;
    final view = scroll.position;
    final by = from < clear
        ? from - clear
        : math.max(0.0, to + clear - (view.viewportDimension - covered));
    if (by == 0) return;
    scroll.jumpTo((view.pixels + by).clamp(0.0, view.maxScrollExtent));
  }

  /// The point of the window that stays over the same place of its page when
  /// the zoom changes: the mouse, or what is between two fingers. Null for the
  /// middle of what is seen, as when a key or a button asked.
  Offset? _about;

  /// The pages are about to be drawn at another zoom, however it was set.
  /// Asked before the new places are known; answers with what puts the pages
  /// back, for when they are.
  VoidCallback? _keepPlace(double viewport, double wide) {
    final old = _zoom;
    if (!_vertical.hasClients || _tops.isEmpty || _viewport <= 0) return null;
    final about =
        _about ??
        Offset(
          _covered.left + (wide - _covered.horizontal) / 2,
          _covered.top + (_viewport - _covered.vertical) / 2,
        );
    final page = _pageAt(_vertical.offset + about.dy);
    final down = (_vertical.offset + about.dy - _tops[page]) / old;
    final across =
        ((_horizontal.hasClients ? _horizontal.offset : 0) +
            about.dx -
            _leftOf(page)) /
        old;
    return () {
      if (page >= _tops.length) return;
      final (_, lastHigh) = session.info.sizes.last;
      final high = _tops.last + lastHigh * _zoom + DocViewer.margin;
      // Where all of a page is to be seen, it starts at the head.
      _putAt(
        _vertical,
        widget.view.fitPage
            ? _tops[page] - 8 - _covered.top
            : _tops[page] + down * _zoom - about.dy,
        high + _covered.bottom - viewport,
      );
      _putAt(
        _horizontal,
        _leftOf(page) + across * _zoom - about.dx,
        _width - wide,
      );
      // Nothing says that by itself.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrolled();
      });
    };
  }

  /// Scrolls to [to] while the pages are being laid out, so that they are
  /// never seen at their new size in the old place.
  static void _putAt(ScrollController scroll, double to, double most) {
    if (!scroll.hasClients) return;
    scroll.position.correctPixels(to.clamp(0.0, math.max(0.0, most)));
  }

  /// A press on the pages takes the keys from a button that Tab went to, so
  /// that Space goes on through the pages and not back to that button.
  void _takeKeys() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || session.typing != null || fieldHasKeys) return;
    if (focus.context?.findAncestorWidgetOfExactType<HoverButton>() != null) {
      focus.unfocus();
    }
  }

  void _signal(PointerSignalEvent event) {
    final by = switch (event) {
      PointerScrollEvent() when commandPressed =>
        event.scrollDelta.dy < 0 ? 1.1 : 1 / 1.1,
      PointerScaleEvent(:final scale) => scale,
      _ => null,
    };
    if (by == null) return;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => _zoomAbout(event.localPosition, _zoom * by),
    );
  }

  Timer? _settles;

  /// Another size, with what is at [about] staying there. The pages are drawn
  /// finely again once the size stays.
  void _zoomAbout(Offset about, double zoom) {
    widget.images.held = true;
    _settles?.cancel();
    _settles = Timer(const Duration(milliseconds: 160), _settled);
    _about = about;
    widget.view.zoomTo(zoom);
  }

  void _settled() {
    _settles?.cancel();
    _about = null;
    widget.images.held = false;
    if (mounted) setState(() {});
  }

  /// The size when two fingers began to pinch; null until they do. Two fingers
  /// that scroll are never quite the same way apart: that is no pinch yet.
  double? _pinched;

  void _pinch(PointerPanZoomUpdateEvent event) {
    if (_pinched == null) {
      if ((event.scale - 1).abs() < 0.03) return;
      _pinched = _zoom / event.scale;
    }
    _zoomAbout(event.localPosition, _pinched! * event.scale);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.view,
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) {
        final view = widget.view;
        final widest = _widest;
        final covered = MediaQuery.paddingOf(context);
        final room =
            constraints.maxWidth - covered.horizontal - 2 * DocViewer.margin;
        final zoom = view.fitWidth
            ? (room / widest).clamp(ViewState.minZoom, ViewState.fitMost)
            : view.fitPage
            ? math
                  .min(
                    room / widest,
                    (constraints.maxHeight - covered.vertical - 16) / _tallest,
                  )
                  .clamp(ViewState.minZoom, ViewState.maxZoom)
            : view.zoom;
        VoidCallback? keep;
        if (zoom != _zoom ||
            covered.top != _covered.top ||
            _tops.length != session.pageCount) {
          if (_tops.length == session.pageCount) {
            keep = _keepPlace(constraints.maxHeight, constraints.maxWidth);
          }
          _zoom = zoom;
          _covered = covered;
          _layOut(zoom);
        }
        _covered = covered;
        _viewport = constraints.maxHeight;
        if (view.shownZoom.value != zoom) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) view.shownZoom.value = zoom;
          });
        }
        final width = math.max(
          constraints.maxWidth,
          widest * zoom + 2 * DocViewer.margin + covered.horizontal,
        );
        _width = width;
        keep?.call();
        final sizes = session.info.sizes;
        final pages = SizedBox(
          width: width,
          child: ListView.builder(
            key: const ValueKey('pages'),
            controller: _vertical,
            padding:
                covered +
                const EdgeInsets.only(
                  top: DocViewer.margin,
                  bottom: DocViewer.margin - DocViewer.gap,
                ),
            itemCount: sizes.length,
            itemExtentBuilder: (index, _) =>
                sizes[index].$2 * zoom + DocViewer.gap,
            itemBuilder: (context, index) => Align(
              alignment: Alignment.topCenter,
              child: AssistantOnPage(
                doing: widget.doing,
                page: index,
                child: PageSheet(
                  reviewing: widget.reviewing,
                  session: session,
                  images: widget.images,
                  page: index,
                  zoom: zoom,
                  actions: widget.actions,
                  onAddress: widget.onAddress,
                  onSuggestion: widget.onSuggestion,
                  onTyped: widget.onTyped,
                  onSavePicture: widget.onSavePicture,
                  onLink: widget.onLink,
                ),
              ),
            ),
          ),
        );
        // The scroll bars and the desk round the pages belong to the pages: a
        // press there does not end the typing.
        return TapRegion(
          groupId: TypingField.group,
          child: Listener(
            onPointerDown: (_) => _takeKeys(),
            onPointerPanZoomStart: (_) => _pinched = null,
            onPointerPanZoomUpdate: _pinch,
            onPointerPanZoomEnd: (_) {
              if (_pinched != null) _settled();
              _pinched = null;
            },
            child: ColoredBox(
              color: context.chrome,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: GlassScroll(
                      // Also where there is nothing beside the pages: with
                      // and without it they would be two lists, and the place
                      // in the one be lost to the other.
                      child: Scrollbar(
                        controller: _horizontal,
                        child: SingleChildScrollView(
                          controller: _horizontal,
                          scrollDirection: Axis.horizontal,
                          child: pages,
                        ),
                      ),
                    ),
                  ),
                  // Over the pages, and in the way of nothing: with the command
                  // key the wheel is asked for here before the list would
                  // scroll by it.
                  Positioned.fill(
                    child: Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerSignal: _signal,
                    ),
                  ),
                  Positioned(
                    top: covered.top + 10,
                    right: 16,
                    child: AssistantTag(doing: widget.doing),
                  ),
                  // Where the caret is, so that an input method opens there.
                  ListenableBuilder(
                    listenable: Listenable.merge([
                      session,
                      session.caretMoves,
                      _vertical,
                      _horizontal,
                    ]),
                    builder: (context, _) {
                      final caret = session.caret;
                      final box = caret == null || caret.$1 >= _tops.length
                          ? const Rect.fromLTWH(0, 0, 24, 12)
                          : _caretBox(caret);
                      return Positioned.fromRect(
                        rect: box,
                        child: TypingField(
                          session: session,
                          height: box.height,
                          dark: widget.images.dark,
                          onTyped: widget.onTyped,
                          onLink: widget.onAddLink,
                          onUndo: widget.onUndo,
                          onRedo: widget.onRedo,
                          onGo: _go,
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}
