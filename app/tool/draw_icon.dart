// Galley icon: a galley proof, the long sheet a printer pulls to be read and
// corrected before the pages are made up: lines of type and one correction.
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

void _draw(Canvas canvas, int size) {
  final s = size / 256.0;
  canvas.scale(s);
  final hand = _Hand(7, 1.6);
  // The marker never thins below a pixel and a half.
  final pen = math.max(10.0, 1.4 / s);
  _tile(canvas, hand, s);

  // The proof: a tall sheet, leaning a little, as it lies on the stone.
  canvas.translate(128, 128);
  canvas.rotate(-0.07);
  final sheet = Path()
    ..addRRect(RRect.fromLTRBR(-60, -86, 60, 86, const Radius.circular(10)));
  canvas.drawPath(hand.shape(sheet), _fill(_paper));

  // Lines of type, left as clay. The third stops short: a word is struck
  // out there, and the caret under it says where the new one goes.
  final type = _fill(_ground);
  final rows = size > 24
      ? const [(-52.0, 38.0), (-20.0, 38.0), (12.0, 4.0), (46.0, 22.0)]
      : const [(-44.0, 36.0), (0.0, 36.0), (44.0, 10.0)];
  for (final (y, end) in rows) {
    canvas.drawPath(
      hand.line(_through([Offset(-38, y), Offset(end, y - 1)]), pen),
      type,
    );
  }
  if (size > 24) {
    canvas.drawPath(
      hand.line(
        _through(const [Offset(14, 30), Offset(27, 8), Offset(40, 30)]),
        pen * 0.8,
      ),
      type,
    );
  }
}

Future<Uint8List> _png(int size) async {
  final recorder = PictureRecorder();
  _draw(Canvas(recorder), size);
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
