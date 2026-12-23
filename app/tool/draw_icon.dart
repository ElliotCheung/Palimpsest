// Galley icon: one clay shape and one pen line on a pale tile. The chosen
// design is a proof a little off register: a slip of clay and its outline in
// pen, a step apart. Three others are kept beside it (see [_designs]).
// Drawn the way a hand would cut the clay and run a felt pen over it: plain
// shapes and a line, steady but not ruled, that swells a little and starts
// and ends lightly. The hand is seeded, so every run draws the same icon.
// Each size is drawn from the same 256-unit geometry, with a heavier line
// when small.
//
// Usage, from app/ (it draws with Flutter's own canvas, so it runs
// through the test runner and needs nothing else installed):
//
//   flutter test tool/draw_icon.dart
//
// It writes windows/runner/resources/app_icon.ico, the mark the sidebar
// shows (images/mark.png) and, for a look at each size,
// build/icon/icon_<size>.png.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

const _tileColor = Color(0xFFF4F2EC);
const _clay = Color(0xFFD98466);
const _ink = Color(0xFF1F1E1B);

/// Every size Windows asks for at 100–200% scale.
const _sizes = [16, 20, 24, 30, 32, 36, 40, 48, 60, 64, 72, 80, 96, 128, 256];

Paint _fill(Color color) => Paint()..color = color;

/// A steady hand with a marker: turns exact outlines into drawn ones.
/// Seeded, so the same icon comes out every time.
class _Hand {
  _Hand(int seed, this.shake) : _random = math.Random(seed);

  final math.Random _random;

  /// How far the hand strays from the line it means to draw, in canvas
  /// units.
  final double shake;

  /// Slow sway in [-1, 1] over t in [0, 1]: two long waves with random
  /// phases, in whole cycles so a closed outline meets itself. A short
  /// stroke has no room to wander, so it sways less.
  double Function(double) _sway(double length) {
    final room = math.min(1.0, length / 220);
    final waves = [
      for (final (reach, weight) in const [(260.0, 1.0), (110.0, 0.35)])
        (
          math.max(1, (length / reach).round()),
          _random.nextDouble() * 2 * math.pi,
          weight,
        ),
    ];
    return (t) {
      var sum = 0.0;
      for (final (cycles, phase, weight) in waves) {
        sum += weight * math.sin(2 * math.pi * cycles * t + phase);
      }
      return room * sum / 1.35;
    };
  }

  /// The outline as a hand would cut it: the same shape, a little off true.
  Path shape(Path exact) {
    final out = Path();
    for (final contour in exact.computeMetrics()) {
      final stray = _sway(contour.length);
      final steps = (contour.length / 2).ceil();
      for (var i = 0; i <= steps; i++) {
        final t = i / steps;
        final at = contour.getTangentForOffset(t * contour.length)!;
        final normal = Offset(-at.vector.dy, at.vector.dx);
        final point = at.position + normal * (shake * stray(t));
        if (i == 0) {
          out.moveTo(point.dx, point.dy);
        } else {
          out.lineTo(point.dx, point.dy);
        }
      }
      if (contour.isClosed) out.close();
    }
    return out;
  }

  /// The outline as one marker stroke: it sways slightly, swells and thins
  /// a little, and starts and ends lightly. A closed outline starts at
  /// [from] (a fraction of the way round), overruns its start and passes
  /// just beside it.
  Path line(Path exact, double width, {double from = 0, double taper = 0.3}) {
    final out = Path();
    for (final contour in exact.computeMetrics()) {
      final stray = _sway(contour.length);
      final press = _sway(contour.length);
      final closed = contour.isClosed;
      final travel = contour.length * (closed ? 1.04 : 1);
      final lead = math.min(width * 2.5, travel / 3);
      final steps = (travel / math.max(0.5, width / 8)).ceil();
      for (var i = 0; i <= steps; i++) {
        final t = i / steps;
        final along = t * travel;
        final at = contour.getTangentForOffset(
          closed ? (from * contour.length + along) % contour.length : along,
        )!;
        final normal = Offset(-at.vector.dy, at.vector.dx);
        final drift = closed ? width * 0.5 * (t - 0.5) : 0.0;
        final point =
            at.position +
            normal * (shake * stray(along / contour.length) + drift);
        final edge = math.min(along, travel - along) / lead;
        final light = 1 - taper * (1 - _ease(edge.clamp(0.0, 1.0)));
        final r =
            width / 2 * light * (1 + 0.07 * press(along / contour.length));
        out.addOval(Rect.fromCircle(center: point, radius: r));
      }
    }
    return out;
  }
}

/// Eases a marker stroke in and out at its ends.
double _ease(double t) => t * t * (3 - 2 * t);

/// A smooth curve through [points], as a hand joins them (Catmull-Rom).
Path _through(List<Offset> points) {
  final path = Path()..moveTo(points.first.dx, points.first.dy);
  for (var i = 0; i < points.length - 1; i++) {
    final before = points[math.max(0, i - 1)];
    final a = points[i];
    final b = points[i + 1];
    final after = points[math.min(points.length - 1, i + 2)];
    final c1 = a + (b - before) / 6;
    final c2 = b - (after - a) / 6;
    path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, b.dx, b.dy);
  }
  return path;
}

/// The tile every stroke sits on: pale, so the clay shape and the pen line
/// are the whole picture.
void _tile(Canvas canvas, _Hand hand) {
  final tile = Path()
    ..addRRect(RRect.fromLTRBR(10, 10, 246, 246, const Radius.circular(60)));
  canvas.drawPath(hand.shape(tile), _fill(_tileColor));
}

/// The designs this file can draw, each one clay shape and one pen line.
/// [_chosen] is the app's icon; the others are kept to be looked at side by
/// side (`build/icon/<name>_<size>.png`).
const _designs = ['register', 'upright', 'gee', 'tray'];
const _chosen = 'register';

/// A turn about a point, as the 4x4 matrix [Path.transform] takes.
Float64List _turn(Offset about, double angle) {
  final c = math.cos(angle), s = math.sin(angle);
  return Float64List.fromList([
    c, s, 0, 0, //
    -s, c, 0, 0, //
    0, 0, 1, 0, //
    about.dx - c * about.dx + s * about.dy,
    about.dy - s * about.dx - c * about.dy,
    0,
    1,
  ]);
}

/// A slab of clay, cut by hand and turned a little.
Path _slab(_Hand hand, Rect box, double turn, [double corner = 22]) {
  final exact = Path()
    ..addRRect(RRect.fromRectAndRadius(box, Radius.circular(corner)));
  return hand.shape(exact).transform(_turn(box.center, turn));
}

void _draw(Canvas canvas, int size, [String design = _chosen]) {
  final s = size / 256.0;
  canvas.scale(s);
  final hand = _Hand(7, 1.6);
  // The pen never thins below a pixel and a half.
  final pen = math.max(11.0, 1.5 / s);
  _tile(canvas, hand);
  final clay = _fill(_clay), ink = _fill(_ink);
  switch (design) {
    case 'upright':
      // What is picked, and the cursor standing at its end.
      canvas.drawPath(
        _slab(hand, const Rect.fromLTRB(50, 84, 172, 176), -0.05, 26),
        clay,
      );
      canvas.drawPath(
        hand.line(
          _through(const [
            Offset(170, 48),
            Offset(175, 92),
            Offset(172, 130),
            Offset(177, 170),
            Offset(174, 210),
          ]),
          pen * 1.1,
          taper: 0.2,
        ),
        ink,
      );
    case 'gee':
      // A slip of clay and a g written over it in one go, its tail
      // running on as the line it starts.
      canvas.drawPath(
        _slab(hand, const Rect.fromLTRB(58, 38, 178, 174), -0.06, 30),
        clay,
      );
      canvas.drawPath(
        hand.line(
          _through(const [
            Offset(152, 92),
            Offset(128, 72),
            Offset(98, 84),
            Offset(92, 114),
            Offset(114, 134),
            Offset(144, 122),
            Offset(156, 92),
            Offset(158, 78),
            Offset(158, 140),
            Offset(150, 190),
            Offset(126, 212),
            Offset(100, 200),
            Offset(104, 176),
            Offset(140, 162),
            Offset(180, 156),
            Offset(220, 146),
          ]),
          pen,
          taper: 0.25,
        ),
        ink,
      );
    case 'tray':
      // A galley is a tray with three sides: the clay stands in it.
      canvas.drawPath(
        _slab(hand, const Rect.fromLTRB(88, 44, 170, 180), 0.07),
        clay,
      );
      canvas.drawPath(
        hand.line(
          _through(const [
            Offset(56, 104),
            Offset(58, 160),
            Offset(64, 194),
            Offset(88, 206),
            Offset(128, 206),
            Offset(168, 205),
            Offset(192, 194),
            Offset(198, 160),
            Offset(200, 100),
          ]),
          pen,
          taper: 0.25,
        ),
        ink,
      );
    default:
      // A proof a little off register: the clay, and its outline in pen,
      // pulled a step to one side.
      canvas.drawPath(
        _slab(hand, const Rect.fromLTRB(64, 62, 168, 206), -0.06),
        clay,
      );
      final outline = Path()
        ..addRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTRB(92, 46, 196, 190),
            const Radius.circular(22),
          ),
        );
      canvas.drawPath(
        hand
            .line(outline, pen, from: 0.62, taper: 0.25)
            .transform(_turn(const Offset(144, 118), 0.04)),
        ink,
      );
  }
}

Future<Uint8List> _png(int size, [String design = _chosen]) async {
  final recorder = PictureRecorder();
  _draw(Canvas(recorder), size, design);
  final image = await recorder.endRecording().toImage(size, size);
  final bytes = await image.toByteData(format: ImageByteFormat.png);
  image.dispose();
  return bytes!.buffer.asUint8List();
}

/// ICO container with PNG-compressed images (Windows Vista and later).
Uint8List _ico(List<Uint8List> images) {
  final header = ByteData(6 + 16 * images.length)
    ..setUint16(2, 1, Endian.little)
    ..setUint16(4, images.length, Endian.little);
  var offset = header.lengthInBytes;
  for (var i = 0; i < images.length; i++) {
    final entry = 6 + 16 * i;
    final dim = _sizes[i] >= 256 ? 0 : _sizes[i];
    header
      ..setUint8(entry, dim)
      ..setUint8(entry + 1, dim)
      ..setUint16(entry + 4, 1, Endian.little)
      ..setUint16(entry + 6, 32, Endian.little)
      ..setUint32(entry + 8, images[i].length, Endian.little)
      ..setUint32(entry + 12, offset, Endian.little);
    offset += images[i].length;
  }
  final out = BytesBuilder()..add(header.buffer.asUint8List());
  images.forEach(out.add);
  return out.toBytes();
}

void main() {
  test('draw the icon', () async {
    final previews = Directory('build/icon')..createSync(recursive: true);
    final images = <Uint8List>[];
    for (final size in _sizes) {
      final png = await _png(size);
      File('${previews.path}/icon_$size.png').writeAsBytesSync(png);
      images.add(png);
    }
    // Every design, large and small, to compare.
    for (final design in _designs) {
      for (final size in const [16, 32, 64, 256]) {
        File(
          '${previews.path}/${design}_$size.png',
        ).writeAsBytesSync(await _png(size, design));
      }
    }
    File('images/mark.png')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(await _png(96));
    final ico = File('windows/runner/resources/app_icon.ico')
      ..writeAsBytesSync(_ico(images));
    // ignore: avoid_print
    print(
      'ICO: ${ico.path} (${ico.lengthSync()} bytes, ${_sizes.length} sizes)',
    );
  });
}
