// A page drawn for a dark window: through the same binding the app uses (see
// engine_test.dart for what it needs), on a made-up file.
import 'dart:math' as math;

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:test/test.dart';

import 'support.dart';

const night = DarkPaper(paper: [38, 37, 34], ink: [224, 220, 210]);

void main() {
  late PalimpsestNative native;
  late int doc;

  setUpAll(() => native = PalimpsestNative.load());
  setUp(
    () =>
        doc = native.call('open', {'path': data('pictures.pdf')})['doc'] as int,
  );
  tearDown(() => native.call('close', {'doc': doc}));

  /// The colour at a point, counted from the foot of the page as the file
  /// does.
  List<int> at(PagePixels page, num x, num y) {
    final scale = page.width / 595;
    final i =
        ((842 - y) * scale).floor() * page.width * 4 + (x * scale).floor() * 4;
    return page.rgba.sublist(i, i + 3);
  }

  int light(List<int> c) => (c[0] * 77 + c[1] * 151 + c[2] * 28) >> 8;

  PagePixels drawn({int page = 0, double scale = 1.5, DarkPaper? dark}) =>
      native.render(doc: doc, page: page, scale: scale, dark: dark)!;

  /// The darkest and the lightest of what lies round a point.
  (int, int) round(PagePixels page, num x, num y, num by) {
    var least = 255, most = 0;
    for (var dx = -by; dx <= by; dx++) {
      for (var dy = -by; dy <= by; dy++) {
        final l = light(at(page, x + dx, y + dy));
        least = math.min(least, l);
        most = math.max(most, l);
      }
    }
    return (least, most);
  }

  test('white is the dark paper and black the light ink', () {
    final page = drawn(dark: night);
    expect(at(page, 20, 20), night.paper);
    final (least, most) = round(page, 90, 795, 20);
    expect(least, light(night.paper));
    expect(most, greaterThan(200));
  });

  test('a colour keeps its hue and can be read', () {
    final page = drawn(scale: 4, dark: night);
    bool any(num from, bool Function(List<int>) test) {
      for (var x = from; x < from + 40; x += .25) {
        for (var y = 768.0; y < 780; y += .25) {
          if (test(at(page, x, y))) return true;
        }
      }
      return false;
    }

    expect(any(50, (c) => c[2] > 230 && c[2] > c[0] + 60), isTrue);
    expect(any(130, (c) => c[0] > 200 && c[0] > c[2] + 120), isTrue);
  });

  test('a photograph stays as it is, only a little dimmer', () {
    final was = drawn(), now = drawn(dark: night);
    for (final (x, y) in [
      (100, 600), (200, 700), // by itself
      (130, 300), (90, 330), // in a circle
      (500, 350), // with a panel on it
      (100, 100), (200, 182), // in strips
    ]) {
      final a = at(was, x, y), b = at(now, x, y);
      for (var i = 0; i < 3; i++) {
        expect(b[i], closeTo(a[i] * 224 / 255, 2), reason: 'at $x, $y');
      }
    }
    // And only there: not outside the circle, nor on the panel.
    expect(at(now, 65, 235), night.paper);
    expect(at(now, 440, 245), night.paper);
  });

  test('strips of one photograph meet', () {
    final now = drawn(scale: 1.37, dark: night);
    for (var y = 61.0; y < 199; y += .5) {
      expect(light(at(now, 140, y)), greaterThan(70), reason: 'at $y');
    }
  });

  test('a drawing and a scan go dark with the page', () {
    final now = drawn(dark: night);
    expect(at(now, 420, 690), night.paper);
    final (least, most) = round(now, 400, 520, 18);
    expect(least, lessThan(70));
    expect(most, lessThan(215));
    expect(most, greaterThan(100));
  });

  test('a map keeps its colours, and the white round it goes dark', () {
    final was = drawn(scale: 3), now = drawn(scale: 3, dark: night);
    for (final (x, y) in [(86, 528), (140, 480), (250, 430)]) {
      final a = at(was, x, y), b = at(now, x, y);
      for (var i = 0; i < 3; i++) {
        expect(b[i], closeTo(a[i] * 224 / 255, 2), reason: 'at $x, $y');
      }
    }
    expect(at(now, 60, 400), night.paper);
    expect(at(now, 285, 545), night.paper);
  });

  test('a page that is dark by itself is left alone', () {
    expect(drawn(page: 1, dark: night).rgba, drawn(page: 1).rgba);
  });

  test('the file does not change by it', () {
    drawn(dark: night);
    expect(native.call('info', {'doc': doc})['changed'], isFalse);
    expect(at(drawn(), 20, 20), [255, 255, 255]);
  });

  test('a page is looked at again once its pictures change', () {
    drawn(dark: night);
    final model = PageModel.fromJson(
      native.call('model', {'doc': doc, 'page': 0}),
    );
    // The chart, which goes dark, gives way to a green picture.
    final chart = model.drawings.firstWhere(
      (d) => d.isImage && d.quad.bounds.contains(420, 200),
    );
    native.call('replaceImage', {
      'doc': doc,
      'page': 0,
      'drawing': chart.drawing,
      'path': data('green.jpg'),
    });
    final was = drawn(), now = drawn(dark: night);
    expect(at(now, 420, 640)[1], closeTo(at(was, 420, 640)[1] * 224 / 255, 2));
  });
}
