import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:palimpsest_core/palimpsest_core.dart' show DarkPaper;

import '../session.dart';
import 'theme.dart';

/// A page as it was last drawn: for which state of the page, and how
/// finely.
class PageImage {
  final ui.Image image;
  final int stamp;
  final double scale;

  /// Whether it was drawn on dark paper.
  final bool dark;
  PageImage(this.image, this.stamp, this.scale, {this.dark = false});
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

  /// Whether pages are drawn on dark paper. Only how they are shown: what is
  /// saved, exported or sent to an assistant keeps the file's own colours.
  bool dark = false;

  /// While the size goes on changing, as under two fingers: a page keeps the
  /// picture it has, however rough, and is drawn once the size stays.
  bool held = false;

  static final _night = DarkPaper(
    paper: _parts(nightSheet),
    ink: _parts(nightInk),
  );

  static List<int> _parts(ui.Color c) => [
    for (final v in [c.r, c.g, c.b]) (v * 255).round(),
  ];

  /// Whether the picture of [page] there is shows it as it is now, however
  /// finely.
  bool fresh(int page) {
    final have = _images[page];
    return have != null &&
        have.stamp == session.stamp(page) &&
        have.dark == dark;
  }

  final _images = <int, PageImage>{};
  final _order = <int>[];
  final _working = <int, (int, double, bool)>{};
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
    if (have != null && fresh(page) && (held || have.scale == scale)) {
      _touch(page);
      return;
    }
    if (_working[page] == (stamp, scale, dark)) return;
    _working[page] = (stamp, scale, dark);
    unawaited(_draw(page, stamp, scale, dark));
  }

  Future<void> _draw(int page, int stamp, double scale, bool dark) async {
    try {
      final pixels = await session.engine.render(
        doc: session.doc,
        page: page,
        scale: scale,
        dark: dark ? _night : null,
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
      if (_disposed || _working[page] != (stamp, scale, dark)) {
        image.dispose();
        return;
      }
      _images.remove(page)?.image.dispose();
      _images[page] = PageImage(image, stamp, scale, dark: dark);
      _touch(page);
      while (_order.length > keep) {
        final old = _order.removeAt(0);
        _images.remove(old)?.image.dispose();
      }
      _listeners[page]?.value++;
    } catch (_) {
      // A page that cannot be drawn stays blank paper.
    } finally {
      if (_working[page] == (stamp, scale, dark)) _working.remove(page);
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
