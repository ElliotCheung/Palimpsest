// Faults a review of 0.2.1 found, each with the file that showed it: words
// that lost their hyphen, letters that were not drawn in a second session,
// and a password that the next save took off again. Through the same binding
// the app uses (see engine_test.dart for what it needs).
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late PalimpsestNative native;
  late Directory tmp;
  final opened = <int>[];

  setUpAll(() {
    native = PalimpsestNative.load();
    tmp = Directory.systemTemp.createTempSync('palimpsest-test');
  });
  tearDown(() {
    for (final doc in opened) {
      native.call('close', {'doc': doc});
    }
    opened.clear();
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  DocInfo openFile(String path, {String? password}) {
    final info = DocInfo.fromJson(
      native.call('open', {'path': path, 'password': ?password}),
    );
    opened.add(info.doc);
    return info;
  }

  String copyOf(String name) {
    final to = p.join(
      tmp.path,
      '${opened.length}-${DateTime.now().microsecondsSinceEpoch}-$name',
    );
    File(data(name)).copySync(to);
    return to;
  }

  PageModel read(int doc, [int page = 0]) => PageModel.fromJson(
    native.call('model', {'doc': doc, 'page': page, 'carets': true}),
  );

  List<String> lines(int doc) => [for (final l in read(doc).lines) l.text];

  group('a word broken at the end of a line', () {
    // Four lines of running text. Two of them end in the middle of a word
    // that is written with a hyphen, one in a word that is not, and one
    // between two years.
    const text = [
      'The miller kept a careful book of every time-',
      'dependent toll the boats paid him, of the well-',
      'known names of the men who rowed, of the for-',
      'tunes they made and lost in the years 1840-',
      '1845, and of the weather on each of the days.',
    ];
    List<(int, int, String)> page(List<String> of) => [
      for (final (i, line) in of.indexed) (50, 340 - 12 * i, line),
    ];
    Json typeMore(int doc) {
      final para = read(doc).paras.first;
      return native.call('type', {
        'doc': doc,
        'page': 0,
        'line': para.lines.first,
        'text': para.text.replaceFirst(
          'The miller',
          'For all of his long life the old miller',
        ),
      });
    }

    test('keeps its hyphen when a page near it writes it with one', () {
      final path = p.join(tmp.path, 'hyphens-near.pdf');
      writePages(path, [
        page(text),
        page(['A time-dependent toll was well-known on that river.']),
      ]);
      final doc = openFile(path).doc;
      final para = read(doc).paras.first;
      expect(para.text, contains('every time-dependent toll'));
      expect(para.text, contains('the well-known names'));
      // No page writes "for-tunes", and none "fortunes": one word, as a
      // line's end mostly breaks one.
      expect(para.text, contains('of the fortunes they made'));
      // Nothing has to stand between two years, or after a slash.
      expect(para.text, contains('the years 1840-1845, and'));

      // The lines break elsewhere now, and the words read as they did.
      final r = typeMore(doc);
      final now = lines(doc).join('\n');
      expect(now, contains('time-dependent'));
      expect(now, contains('well-known'));
      expect(now, contains('1840-1845'));
      expect(now, isNot(contains('time- ')));
      expect(r['note'], anyOf(isNull, contains('fortunes')));
    });

    test('with nothing near to go by, is told when it becomes one word', () {
      final path = p.join(tmp.path, 'hyphens-alone.pdf');
      writePages(path, [page(text)]);
      final doc = openFile(path).doc;
      final para = read(doc).paras.first;
      // A guess: most words a line's end breaks are one word.
      expect(para.text, contains('every timedependent toll'));
      final r = typeMore(doc);
      expect(lines(doc).join('\n'), contains('timedependent'));
      // And said, with the words it was made for.
      expect(r['note'], contains('"timedependent"'));
      expect(r['note'], contains('hyphen'));
      // A change that leaves the lines' ends where they were says nothing.
      native.call('undo', {'doc': doc});
      final same = native.call('type', {
        'doc': doc,
        'page': 0,
        'line': para.lines.first,
        'text': para.text.replaceFirst('careful', 'good'),
      });
      expect(lines(doc).first, endsWith('time-'));
      expect(same['note'], isNull);
    });
  });

  test('letters the file\'s font lacks are drawn in a later session too', () {
    // How much ink stands where the line shows the characters from [from] on.
    int ink(int doc, String words, String from) {
      final m = read(doc);
      final line = m.lines.firstWhere((l) => l.text.contains(words));
      final box = line.quad.bounds;
      final start = box.left + line.carets[line.text.indexOf(from)];
      final pixels = native.render(
        doc: doc,
        page: 0,
        scale: 2,
        clip: [start, box.top, box.right, box.bottom],
      )!;
      var dark = 0;
      for (var i = 0; i < pixels.rgba.length; i += 4) {
        if (pixels.rgba[i] < 128) dark++;
      }
      return dark;
    }

    void put(int doc, String starts, String text) {
      final line = read(doc).lines.firstWhere((l) => l.text.startsWith(starts));
      final r = EditResult.fromJson(
        native.call('editLine', {
          'doc': doc,
          'page': 0,
          'line': line.line,
          'text': text,
        }),
      );
      // The subset in the file has none of these capitals.
      expect(r.font, isNotNull);
    }

    final path = copyOf('latex.pdf');
    var doc = openFile(path).doc;
    put(doc, 'layers, and the misfit', 'layers, and the misfit QUX is');
    final once = ink(doc, 'misfit QUX', 'QUX');
    expect(once, greaterThan(100));
    native.call('save', {'doc': doc});
    native.call('close', {'doc': doc});
    opened.remove(doc);

    // The font that stood in is in the file now, cut down to Q, U and X.
    // Other letters need one again, and it must not go by the first one's
    // name on the page.
    doc = openFile(path).doc;
    put(doc, 'state the assumptions', 'state the assumptions that JKW hold.');
    expect(ink(doc, 'that JKW', 'JKW'), greaterThan(100));
    expect(ink(doc, 'misfit QUX', 'QUX'), once);
    native.call('save', {'doc': doc});
    native.call('close', {'doc': doc});
    opened.remove(doc);

    doc = openFile(path).doc;
    expect(ink(doc, 'that JKW', 'JKW'), greaterThan(100));
    expect(ink(doc, 'misfit QUX', 'QUX'), once);
  });

  group('a save that keeps the protection', () {
    void change(int doc) {
      final line = read(doc).lines.firstWhere((l) => l.editable);
      native.call('editLine', {
        'doc': doc,
        'page': 0,
        'line': line.line,
        'text': '${line.text} x',
      });
    }

    test('keeps a password that an earlier save set', () {
      final path = copyOf('latex.pdf');
      final doc = openFile(path).doc;
      native.call('save', {
        'doc': doc,
        'protect': 'password',
        'userPassword': 'new words',
      });
      final info = DocInfo.fromJson(native.call('info', {'doc': doc}));
      expect(info.encrypted, isTrue);
      expect(info.restricted, isFalse);
      expect(info.mayChange, isTrue);
      change(doc);
      native.call('save', {'doc': doc});
      expect(openFile(path).locked, isTrue);
      expect(openFile(path, password: 'new words').locked, isFalse);
      // A copy is protected as the file is, too.
      final copy = p.join(tmp.path, 'copy-of-protected.pdf');
      native.call('save', {'doc': doc, 'path': copy, 'copy': true});
      expect(openFile(copy).locked, isTrue);
    });

    test('leaves off one that an earlier save took off, and a file opened '
        'with one password is saved with another, more than once', () {
      final path = copyOf('enc-user.pdf');
      final doc = openFile(path, password: 'boss').doc;
      native.call('save', {'doc': doc, 'protect': 'none'});
      expect(
        DocInfo.fromJson(native.call('info', {'doc': doc})).encrypted,
        isFalse,
      );
      change(doc);
      native.call('save', {'doc': doc});
      expect(openFile(path).locked, isFalse);

      native.call('save', {
        'doc': doc,
        'protect': 'password',
        'userPassword': 'another',
      });
      change(doc);
      native.call('save', {'doc': doc});
      expect(openFile(path).locked, isTrue);
      expect(openFile(path, password: 'another').locked, isFalse);
    });
  });
}
