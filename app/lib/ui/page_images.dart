import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../session.dart';

/// A page as it was last drawn: for which state of the page, and how
/// finely.
class PageImage {
  final ui.Image image;
  final int stamp;
  final double scale;
  PageImage(this.image, this.stamp, this.scale);
}

/// The drawn pages of one document. A page is drawn by the engine off the
/// UI isolate; until a fresh picture is there, the last one stays up, so a
/// change never flashes white.
class PageImages {
  final DocSession session;

  /// How many pages are kept, and the most pixels one may have.
  final int keep;
  final double maxPixels;

  PageImages(this.session, {this.keep = 10, this.maxPixels = 12e6});

  final _images = <int, PageImage>{};
  final _order = <int>[];
  final _working = <int, (int, double)>{};
  final _listeners = <int, ValueNotifier<int>>{};
  bool _disposed = false;

  /// Ticks whenever a new picture of [page] is ready.
  ValueListenable<int> watch(int page) =>
      _listeners[page] ??= ValueNotifier<int>(0);

  /// The picture of [page] there is now, whatever its state.
  PageImage? now(int page) => _images[page];

  /// How finely [page] is drawn for [zoom] on this screen: no more pixels
  /// than [maxPixels], in steps, so a small change of zoom reuses a picture.
  double scaleFor(int page, double zoom, double devicePixelRatio) {
    final (w, h) = session.info.sizes[page];
    final most = math.sqrt(maxPixels / math.max(1, w * h));
    final wanted = math.min(zoom * devicePixelRatio, most);
    return math.max(0.125, (wanted * 8).ceil() / 8);
  }

  /// Asks for [page] at [scale], unless it is there or on its way.
  void want(int page, double scale) {
    if (_disposed || session.locked) return;
    final stamp = session.stamp(page);
    final have = _images[page];
    if (have != null && have.stamp == stamp && have.scale == scale) {
      _touch(page);
      return;
    }
    if (_working[page] == (stamp, scale)) return;
    _working[page] = (stamp, scale);
    unawaited(_draw(page, stamp, scale));
  }

  Future<void> _draw(int page, int stamp, double scale) async {
    try {
      final pixels = await session.engine.render(
        doc: session.doc,
        page: page,
        scale: scale,
      );
      if (pixels == null || _disposed) return;
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        pixels.rgba,
        pixels.width,
        pixels.height,
        ui.PixelFormat.rgba8888,
        done.complete,
      );
      final image = await done.future;
      // Asked for again meanwhile (the page changed, or the zoom): that
      // picture is on its way, and this one would only flash by.
      if (_disposed || _working[page] != (stamp, scale)) {
        image.dispose();
        return;
      }
      _images.remove(page)?.image.dispose();
      _images[page] = PageImage(image, stamp, scale);
      _touch(page);
      while (_order.length > keep) {
        final old = _order.removeAt(0);
        _images.remove(old)?.image.dispose();
      }
      _listeners[page]?.value++;
    } catch (_) {
      // A page that cannot be drawn stays blank paper.
    } finally {
      if (_working[page] == (stamp, scale)) _working.remove(page);
    }
  }

  void _touch(int page) {
    _order
      ..remove(page)
      ..add(page);
  }

  void dispose() {
    _disposed = true;
    for (final entry in _images.values) {
      entry.image.dispose();
    }
    _images.clear();
    for (final l in _listeners.values) {
      l.dispose();
    }
    _listeners.clear();
  }
}
