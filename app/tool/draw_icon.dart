// Galley icon: a sheet and the pen that is writing on it. Two other designs
// are kept beside it (see [_designs]): a page with a text cursor, and a
// proofreader's insertion mark.
// Drawn the way a marker would put it on a clay tile: plain shapes and a
// few lines, steady but not ruled, that swell a little and start and end
// lightly. The hand is seeded, so every run draws the same icon. Each size
// is drawn from the same 256-unit geometry, with a heavier line and less
// detail when small.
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

const _ground = Color(0xFFC96A4B);
const _paper = Color(0xFFFFFDFA);
const _ochre = Color(0xFFE3B657);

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

/// The tile every stroke sits on.
void _tile(Canvas canvas, _Hand hand, double s) {
  final tile = Path()
    ..addRRect(RRect.fromLTRBR(10, 10, 246, 246, const Radius.circular(60)));
  final cut = hand.shape(tile);
  canvas.drawPath(cut, _fill(_ground));
}

/// The designs this file can draw. [_chosen] is the app's icon; the others
/// are kept to be looked at side by side (`build/icon/<name>_<size>.png`).
const _designs = ['nib', 'cursor', 'insert'];
const _chosen = 'nib';

void _draw(Canvas canvas, int size, [String design = _chosen]) {
  final s = size / 256.0;
  canvas.scale(s);
  final hand = _Hand(7, 1.6);
  // The marker never thins below a pixel and a half.
  final pen = math.max(10.0, 1.4 / s);
  _tile(canvas, hand, s);
  final small = size <= 24;
  final paper = _fill(_paper), ochre = _fill(_ochre);
  switch (design) {
    case 'insert':
      // How a proof says "add this": lines of type, a caret under the place,
      // and the new word written above it.
      final heavy = pen * (small ? 1.9 : 1.5);
      Path stroke(double x0, double y0, double x1, double y1, [double? w]) =>
          hand.line(_through([Offset(x0, y0), Offset(x1, y1)]), w ?? heavy);
      canvas.drawPath(stroke(52, 136, 204, 133), paper);
      if (!small) canvas.drawPath(stroke(52, 196, 150, 194), paper);
      canvas.drawPath(
        stroke(112, small ? 78 : 84, 186, small ? 76 : 82),
        ochre,
      );
      canvas.drawPath(
        hand.line(
          _through([
            Offset(128, small ? 200 : 178),
            Offset(149, small ? 158 : 150),
            Offset(170, small ? 200 : 178),
          ]),
          heavy * 0.9,
          taper: 0.2,
        ),
        ochre,
      );
    case 'nib':
      // A sheet, and the pen that is writing on it.
      canvas.translate(128, 128);
      canvas.save();
      canvas.rotate(-0.06);
      final sheet = Path()
        ..addRRect(
          RRect.fromLTRBR(-66, -88, 50, 84, const Radius.circular(10)),
        );
      canvas.drawPath(hand.shape(sheet), paper);
      final clay = _fill(_ground);
      canvas.drawPath(
        hand.line(_through(const [Offset(-44, -52), Offset(26, -54)]), pen),
        clay,
      );
      canvas.drawPath(
        hand.line(
          _through([const Offset(-44, -16), Offset(small ? -20 : -8, -17)]),
          pen,
        ),
        clay,
      );
      canvas.restore();
      // The nib: a point, two shoulders and the start of its barrel.
      const tip = Offset(2, -8);
      const d = Offset(0.7071, 0.7071), n = Offset(0.7071, -0.7071);
      Offset at(double t, double w) => tip + d * t + n * w;
      final nib = Path()
        ..moveTo(tip.dx, tip.dy)
        ..quadraticBezierTo(
          at(16, 22).dx,
          at(16, 22).dy,
          at(46, 30).dx,
          at(46, 30).dy,
        )
        ..quadraticBezierTo(
          at(66, 30).dx,
          at(66, 30).dy,
          at(76, 21).dx,
          at(76, 21).dy,
        )
        ..lineTo(at(122, 21).dx, at(122, 21).dy)
        ..lineTo(at(122, -21).dx, at(122, -21).dy)
        ..lineTo(at(76, -21).dx, at(76, -21).dy)
        ..quadraticBezierTo(
          at(66, -30).dx,
          at(66, -30).dy,
          at(46, -30).dx,
          at(46, -30).dy,
        )
        ..quadraticBezierTo(at(16, -22).dx, at(16, -22).dy, tip.dx, tip.dy)
        ..close();
      canvas.drawPath(hand.shape(nib), ochre);
      if (!small) {
        canvas.drawPath(
          hand.line(_through([at(10, 0), at(44, 0)]), pen * 0.55, taper: 0.1),
          clay,
        );
        canvas.drawCircle(at(50, 0), pen * 0.62, clay);
      }
    default:
      // A page with a turned corner and a text cursor standing in its lines.
      canvas.translate(128, 128);
      canvas.rotate(-0.05);
      final sheet = Path()
        ..moveTo(-62, -76)
        ..quadraticBezierTo(-62, -88, -50, -88)
        ..lineTo(26, -88)
        ..lineTo(62, -52)
        ..lineTo(62, 76)
        ..quadraticBezierTo(62, 88, 50, 88)
        ..lineTo(-50, 88)
        ..quadraticBezierTo(-62, 88, -62, 76)
        ..close();
      canvas.drawPath(hand.shape(sheet), paper);
      final clay = _fill(_ground);
      if (!small) {
        canvas.drawPath(
          hand.line(
            _through(const [Offset(24, -84), Offset(26, -54), Offset(58, -52)]),
            pen * 0.8,
          ),
          clay,
        );
      }
      final rows = small
          ? const [(-30.0, -40.0, -6.0), (30.0, -40.0, 30.0)]
          : const [
              (-36.0, -40.0, -8.0),
              (0.0, -40.0, 4.0),
              (36.0, -40.0, 34.0),
            ];
      for (final (y, x0, x1) in rows) {
        canvas.drawPath(
          hand.line(_through([Offset(x0, y), Offset(x1, y - 1)]), pen),
          clay,
        );
      }
      // The cursor, in ochre, with its two small bars.
      final x = small ? 22.0 : 26.0;
      canvas.drawPath(
        hand.line(
          _through([Offset(x, -26), Offset(x + 1, 62)]),
          pen * 1.2,
          taper: 0.1,
        ),
        ochre,
      );
      if (!small) {
        for (final y in const [-28.0, 64.0]) {
          canvas.drawPath(
            hand.line(
              _through([Offset(x - 12, y), Offset(x + 13, y)]),
              pen * 0.9,
            ),
            ochre,
          );
        }
      }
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
