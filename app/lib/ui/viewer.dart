import 'dart:math' as math;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';

import '../host.dart';
import '../session.dart';
import '../view_state.dart';
import 'page_images.dart';
import 'page_sheet.dart';
import 'theme.dart';

/// The pages of the open file, one under the other, as large as the window
/// lets them be or as the person set.
class DocViewer extends StatefulWidget {
  final DocSession session;
  final PageImages images;
  final ViewState view;
  final ValueChanged<String>? onAddress;
  final ValueChanged<Suggestion>? onSuggestion;
  final void Function(Typing typed, bool kept)? onTyped;
  final ValueChanged<PickedDrawing>? onSavePicture;
  const DocViewer({
    super.key,
    required this.session,
    required this.images,
    required this.view,
    this.onAddress,
    this.onSuggestion,
    this.onTyped,
    this.onSavePicture,
  });

  /// Room round the pages, and between them.
  static const margin = 24.0, gap = 16.0;

  @override
  State<DocViewer> createState() => _DocViewerState();
}

class _DocViewerState extends State<DocViewer> {
  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  double _zoom = 1;
  double _viewport = 0;
  List<double> _tops = const [];

  DocSession get session => widget.session;

  @override
  void initState() {
    super.initState();
    _vertical.addListener(_scrolled);
    session.jump.addListener(_jump);
  }

  @override
  void didUpdateWidget(DocViewer old) {
    super.didUpdateWidget(old);
    if (old.session != session) {
      old.session.jump.removeListener(_jump);
      session.jump.addListener(_jump);
    }
  }

  @override
  void dispose() {
    session.jump.removeListener(_jump);
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  double get _widest =>
      session.info.sizes.fold(1.0, (w, s) => math.max(w, s.$1));

  /// Where each page starts, for the zoom in use.
  void _layOut(double zoom) {
    var y = DocViewer.margin;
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
    session.page = _pageAt(_vertical.offset + _viewport * 0.35);
  }

  void _jump() {
    final to = session.jump.value;
    if (to == null) return;
    void go() {
      if (!mounted || !_vertical.hasClients || to.page >= _tops.length) return;
      final target =
          _tops[to.page] + (to.y ?? 0) * _zoom - (to.y == null ? 8 : 60);
      _vertical.jumpTo(target.clamp(0.0, _vertical.position.maxScrollExtent));
    }

    if (_vertical.hasClients) {
      go();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => go());
    }
  }

  /// Sets the zoom and keeps what was in the middle of the window there.
  void _zoomBy(double factor) {
    final old = _zoom;
    final view = widget.view;
    view.zoomTo(old * factor);
    if (!_vertical.hasClients) return;
    final middle = _vertical.offset + _viewport / 2;
    final page = _pageAt(middle);
    final within = (middle - _tops[page]) / old;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_vertical.hasClients || page >= _tops.length) return;
      final target = _tops[page] + within * _zoom - _viewport / 2;
      _vertical.jumpTo(target.clamp(0.0, _vertical.position.maxScrollExtent));
    });
  }

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !commandPressed) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _zoomBy(event.scrollDelta.dy < 0 ? 1.1 : 1 / 1.1);
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.view,
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) {
        final view = widget.view;
        final widest = _widest;
        final room = constraints.maxWidth - 2 * DocViewer.margin;
        final zoom = view.fitWidth
            ? (room / widest).clamp(ViewState.minZoom, ViewState.fitMost)
            : view.zoom;
        if (zoom != _zoom || _tops.length != session.pageCount) {
          _zoom = zoom;
          _layOut(zoom);
        }
        _viewport = constraints.maxHeight;
        if (view.shownZoom.value != zoom) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) view.shownZoom.value = zoom;
          });
        }
        final width = math.max(
          constraints.maxWidth,
          widest * zoom + 2 * DocViewer.margin,
        );
        final sizes = session.info.sizes;
        final pages = SizedBox(
          width: width,
          child: ListView.builder(
            key: const ValueKey('pages'),
            controller: _vertical,
            padding: const EdgeInsets.only(
              top: DocViewer.margin,
              bottom: DocViewer.margin - DocViewer.gap,
            ),
            itemCount: sizes.length,
            itemExtentBuilder: (index, _) =>
                sizes[index].$2 * zoom + DocViewer.gap,
            itemBuilder: (context, index) => Align(
              alignment: Alignment.topCenter,
              child: PageSheet(
                session: session,
                images: widget.images,
                page: index,
                zoom: zoom,
                onAddress: widget.onAddress,
                onSuggestion: widget.onSuggestion,
                onTyped: widget.onTyped,
                onSavePicture: widget.onSavePicture,
              ),
            ),
          ),
        );
        return Listener(
          onPointerSignal: _signal,
          child: ColoredBox(
            color: context.chrome,
            child: width > constraints.maxWidth + 0.5
                ? Scrollbar(
                    controller: _horizontal,
                    child: SingleChildScrollView(
                      controller: _horizontal,
                      scrollDirection: Axis.horizontal,
                      child: pages,
                    ),
                  )
                : pages,
          ),
        );
      },
    ),
  );
}
