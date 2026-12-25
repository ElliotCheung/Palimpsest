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

  /// How many dark points a part of a page has.
  int inkIn(int doc, List<double> box) {
    final pixels = native.render(doc: doc, page: 0, scale: 2, clip: box)!;
    var dark = 0;
    for (var i = 0; i < pixels.rgba.length; i += 4) {
      if (pixels.rgba[i] < 128) dark++;
    }
    return dark;
  }

  group('what is on a page beside its running text', () {
    // Twenty-four lines of a column, as wide as each other: a paragraph of
    // four lines, the last of them short, again and again. `from`: with which
    // of its lines the page starts.
    const four = [
      'The river takes its time below the mill, and the men who row on it',
      'take theirs, since nobody was ever paid for a boat that came in too',
      'early. In the evening they tell each other what the water has done,',
      'and nobody believes it.',
    ];
    List<(int, int, String)> column(int from) => [
      for (var i = 0; i < 24; i++) (50, 340 - 12 * i, four[(i + from) % 4]),
    ];
    Json lengthen(int doc) {
      final para = read(doc).paras.firstWhere(
        (p) => p.text.startsWith('The river takes') && p.lines.length >= 4,
      );
      return native.call('type', {
        'doc': doc,
        'page': 0,
        'line': para.lines.first,
        'text': para.text.replaceFirst(
          'its time below',
          'all of its time, as it always has and as it always will, below',
        ),
      });
    }

    test('a head that says something else on each page is no text', () {
      final path = p.join(tmp.path, 'heads.pdf');
      const heads = [
        'Of the river and the mill, and who was there first of the two',
        'What the ferryman said about it, and the others who were asked',
        'How the boats got their names, with what was painted on each',
        'The weather of that year, as far as anybody still remembers it',
      ];
      // Each page ends two lines into a paragraph.
      writePages(path, [
        for (final (i, head) in heads.indexed)
          [(50, 370, head), ...column(i.isEven ? 2 : 0)],
      ]);
      final doc = openFile(path).doc;
      final last = read(doc).lines.lastWhere((l) => l.text == four[1]);
      final para = PagePara.fromJson(
        native.call('paragraph', {
              'doc': doc,
              'page': 0,
              'line': last.line,
            })['para']
            as Json,
      );
      for (final head in heads) {
        expect(para.text, isNot(contains(head)));
      }
      lengthen(doc);
      for (final (i, head) in heads.indexed) {
        final first = read(doc, i).lines.first;
        expect(first.text, head);
        expect(first.quad.bounds.top, lessThan(30));
      }
    });

    test('pages that only look alike keep their text to themselves', () {
      String at(int count) {
        final path = p.join(tmp.path, 'alone-$count.pdf');
        writePages(path, [for (var i = 0; i < count; i++) column(0)]);
        return path;
      }

      // Two of them can be a text that ends a paragraph at the foot of a page
      // by chance: it goes on, and that is said.
      var doc = openFile(at(2)).doc;
      var r = lengthen(doc);
      if ((r['touched'] as List).length > 1) {
        expect(r['note'], contains('Lines went on to page 2'));
      }
      // Five of them in a row are not.
      doc = openFile(at(5)).doc;
      final before = [for (final l in read(doc, 1).lines) l.text];
      try {
        r = lengthen(doc);
        expect(r['touched'], [0]);
      } on EngineError catch (e) {
        expect(e.code, 'no-room');
      }
      expect([for (final l in read(doc, 1).lines) l.text], before);
    });

    test('the labels of a table\'s rows are no paragraph', () {
      const rows = [
        ('Money that the boats brought in all year', '4,120'),
        ('Wood and nails for the wheel and the roof', '1,310'),
        ('What was paid to the men on the river bank', '(220)'),
        ('Money that was left over at the very end', '2,900'),
      ];
      String cells(double rule) => [
        for (final (i, (label, sum)) in rows.indexed) ...[
          'BT /F1 10 Tf 1 0 0 1 50 ${340 - 14 * i} Tm ($label) Tj ET',
          'BT /F1 10 Tf 1 0 0 1 320 ${340 - 14 * i} Tm ($sum) Tj ET',
          if (rule > 0) '$rule w 50 ${336 - 14 * i} m 350 ${336 - 14 * i} l S',
        ],
      ].join('\n');
      for (final rule in [0.0, 0.5]) {
        final path = p.join(tmp.path, 'table-$rule.pdf');
        writeContents(path, [
          // Brackets are escaped in a string of a page's content.
          cells(rule).replaceAll('((220))', r'(\(220\))'),
        ]);
        final doc = openFile(path).doc;
        final m = read(doc);
        final para = m.paraOf(
          m.lines.firstWhere((l) => l.text.startsWith('Money that the')),
        )!;
        expect(para.text, rows.first.$1);
        native.call('type', {
          'doc': doc,
          'page': 0,
          'line': para.lines.first,
          'text': '${para.text} and more',
        });
        final now = lines(doc);
        expect(now, contains('${rows.first.$1} and more'));
        for (final (label, sum) in rows.skip(1)) {
          expect(now, containsAll([label, sum]));
        }
      }
    });

    test('what is drawn inside a clip is still there after it moves', () {
      final path = p.join(tmp.path, 'clips.pdf');
      writeContents(path, [
        [
          for (final (i, line) in four.take(3).indexed)
            'BT /F1 10 Tf 1 0 0 1 50 ${340 - 12 * i} Tm ($line) Tj ET',
          for (final (i, cell) in ['Depth', 'Width'].indexed)
            'q 50 ${280 - 16 * i - 4} 150 14 re W n '
                'BT /F1 10 Tf 1 0 0 1 53 ${280 - 16 * i} Tm ($cell) Tj ET Q',
        ].join('\n'),
      ]);
      final doc = openFile(path).doc;
      int inkOf(String cell) {
        final b = read(
          doc,
        ).lines.firstWhere((l) => l.text.startsWith(cell)).quad.bounds;
        return inkIn(doc, [b.left - 1, b.top - 1, b.right + 1, b.bottom + 1]);
      }

      final depth = inkOf('Depth'), width = inkOf('Width');
      expect(depth, greaterThan(50));
      final para = read(doc).paras.first;
      final more = List.filled(5, 'and nobody was ever told how it went on');
      native.call('type', {
        'doc': doc,
        'page': 0,
        'line': para.lines.first,
        'text': '${para.text} ${more.join(' ')}',
      });
      expect(inkOf('Depth'), closeTo(depth, depth * 0.1));
      expect(inkOf('Width'), closeTo(width, width * 0.1));
      // Text that gets longer than its clip shows as well.
      final cell = read(doc).lines.firstWhere((l) => l.text == 'Width');
      native.call('editLine', {
        'doc': doc,
        'page': 0,
        'line': cell.line,
        'text': 'Width of the river where the old ferry used to cross it',
      });
      final b = read(
        doc,
      ).lines.firstWhere((l) => l.text.startsWith('Width')).quad.bounds;
      expect(b.right, greaterThan(230));
      expect(
        inkIn(doc, [205, b.top - 1, b.right + 1, b.bottom + 1]),
        greaterThan(100),
      );
    });

    test('a line slanted by its matrix is one line', () {
      final path = p.join(tmp.path, 'slanted.pdf');
      writeContents(path, [
        'BT /F1 11 Tf 1 0 0.25 1 50 300 Tm (A slanted line that is ) Tj '
            '(written in three ) Tj (pieces by its maker.) Tj ET',
      ]);
      expect(lines(openFile(path).doc), [
        'A slanted line that is written in three pieces by its maker.',
      ]);
    });
  });

  group('links the person puts there', () {
    List<PageLink> links(int doc, [int page = 0]) => [
      for (final l
          in native.call('links', {'doc': doc, 'page': page})['links'] as List)
        PageLink.fromJson(l as Json),
    ];

    test('lead to an address or a place, are changed, taken off, undone, and '
        'saved', () {
      final path = p.join(tmp.path, 'links.pdf');
      writePages(path, [
        [(50, 300, 'See the second page'), (50, 286, 'or the web for more.')],
        [(50, 300, 'The second page')],
      ]);
      final doc = openFile(path).doc;
      final lines = read(doc).lines;
      List<double> box(PageLine l) {
        final b = l.quad.bounds;
        return [b.left, b.top, b.right, b.bottom];
      }

      // Over two lines: one link with a box for each.
      native.call('editLinks', {
        'doc': doc,
        'parts': [
          {
            'page': 0,
            'boxes': [box(lines[0]), box(lines[1])],
          },
        ],
        'uri': ' https://example.com/a b?q=\u4e95 ',
      });
      var now = links(doc).single;
      expect(now.uri, 'https://example.com/a%20b?q=%E4%BA%95');
      expect(now.boxes, hasLength(2));
      expect(now.boxes[1].top, closeTo(lines[1].quad.bounds.top, 0.1));

      final there = read(doc, 1).lines.single.quad.bounds.top;
      native.call('editLinks', {
        'doc': doc,
        'change': [
          {'page': 0, 'link': now.link},
        ],
        'to': {'page': 1, 'y': there},
      });
      now = links(doc).single;
      expect((now.uri, now.page), (null, 1));
      expect(now.y, closeTo(there, 0.5));
      expect(now.boxes, hasLength(2));

      final copy = p.join(tmp.path, 'links-saved.pdf');
      native.call('save', {'doc': doc, 'path': copy, 'copy': true});
      final saved = links(openFile(copy).doc).single;
      expect((saved.page, saved.boxes.length), (1, 2));

      native.call('editLinks', {
        'doc': doc,
        'drop': [
          {'page': 0, 'link': now.link},
        ],
      });
      expect(links(doc), isEmpty);
      for (var i = 0; i < 3; i++) {
        native.call('undo', {'doc': doc});
      }
      expect(links(doc), isEmpty);
      native.call('redo', {'doc': doc});
      expect(links(doc).single.uri, startsWith('https://example.com'));
    });

    test('go with their words when these are typed elsewhere', () {
      final path = p.join(tmp.path, 'links-go.pdf');
      writePages(path, [
        [(50, 300, 'The page on example is short')],
      ]);
      final doc = openFile(path).doc;
      final line = read(doc).lines.single, b = line.quad.bounds;
      final at = line.text.indexOf('example');
      native.call('editLinks', {
        'doc': doc,
        'parts': [
          {
            'page': 0,
            'boxes': [
              [
                b.left + line.carets[at],
                b.top,
                b.left + line.carets[at + 7],
                b.bottom,
              ],
            ],
          },
        ],
        'uri': 'https://example.com',
      });
      final was = links(doc).single.box.left;
      native.call('type', {
        'doc': doc,
        'page': 0,
        'line': 0,
        'text': 'The other page on example is short',
      });
      expect(links(doc).single.box.left, greaterThan(was + 15));
    });
  });

  test('the letters of a line say what they are set in', () {
    final path = p.join(tmp.path, 'fonts.pdf');
    writeContents(path, [
      'BT /F1 10 Tf 1 0 0 1 50 300 Tm (Small words and ) Tj '
          '/F1 14 Tf (large ones) Tj ET',
    ]);
    final line = read(openFile(path).doc).lines.single;
    expect(
      [for (final f in line.fonts) (f.from, f.size)],
      [(0, 10.0), (line.text.indexOf('large'), 14.0)],
    );
    expect(line.fonts.first.bold, isFalse);
  });

  test(
    'the bold face of a font collection is another one than the upright',
    () {
      // Both faces are in one file, as in the Times and Helvetica of a Mac.
      final fonts = Directory(p.join(tmp.path, 'fonts'))..createSync();
      File(copyOf('two-faces.ttc')).renameSync(p.join(fonts.path, 'bars.ttc'));
      native.call('config', {
        'fontFolders': [fonts.path],
      });
      addTearDown(() => native.call('config', {'fontFolders': <String>[]}));
      final doc = openFile(copyOf('latex.pdf')).doc;
      int line() => read(
        doc,
      ).lines.indexWhere((l) => l.text.startsWith('Logging-while-drilling'));
      void set(int from, int to, Map<String, Object> style) =>
          native.call('style', {
            'doc': doc,
            'page': 0,
            'line': line(),
            'from': from,
            'to': to,
            ...style,
          });
      set(0, 22, {'font': 'Palimpsest Bars'});
      set(8, 13, {'bold': true});
      List<(int, String, bool)> faces() => [
        for (final f in read(doc).lines[line()].fonts.take(3))
          (f.from, f.font, f.bold),
      ];
      const want = [
        (0, 'Palimpsest Bars Regular', false),
        (8, 'Palimpsest Bars Bold', true),
        (13, 'Palimpsest Bars Regular', false),
      ];
      expect(faces(), want);
      set(8, 13, {'bold': false});
      expect(faces().first, want.first);
      expect(faces().any((f) => f.$3), isFalse);
    },
  );

  test('no line of Chinese starts with a closing mark, and all end at the '
      'margin', () {
    final doc = openFile(copyOf('xelatex-cjk.pdf')).doc;
    final para = read(doc).paras.firstWhere((p) => p.text.contains('随钻电磁测井仪器'));
    final edge = read(doc).lines[para.lines.first].quad.bounds.right;
    for (var n = 1; n < 34; n++) {
      // Letters the file's own font has: not every computer has a Chinese one.
      final want = para.text.replaceRange(10, 10, '电磁' * n);
      final r = ParaChange.fromJson(
        native.call('type', {
          'doc': doc,
          'page': 0,
          'line': para.lines.first,
          'text': want,
        }),
      );
      expect(r.para.text, want);
      final m = read(doc);
      final set = [for (final k in r.para.lines) m.lines[k]];
      for (final line in set) {
        expect('，。、；：）」』！？'.contains(line.text[0]), isFalse, reason: line.text);
      }
      for (final line in set.take(set.length - 1)) {
        expect(line.quad.bounds.right, closeTo(edge, 0.7), reason: line.text);
      }
      native.call('undo', {'doc': doc});
    }
  });

  test('the bar over letters stays when the first of them is typed over', () {
    const text =
        'BT /F1 10 Tf 1 0 0 1 50 300 Tm '
        '(The mean of the two is written AB in the book) Tj ET';
    // Where the letters stand is read first, and the bar drawn from there.
    final bare = p.join(tmp.path, 'bare.pdf');
    writeContents(bare, [text]);
    final line = read(openFile(bare).doc).lines.single;
    final at = line.text.indexOf('AB');
    final left = line.quad.bounds.left;
    final (x0, x1) = (left + line.carets[at], left + line.carets[at + 2]);
    final path = p.join(tmp.path, 'bar.pdf');
    writeContents(path, [
      '$text 0.5 w ${x0.toStringAsFixed(2)} 308 m '
          '${x1.toStringAsFixed(2)} 308 l S',
    ]);
    final doc = openFile(path).doc;
    final over = [x0 - 2, 91.0, x1 + 2, 92.6];
    final before = inkIn(doc, over);
    expect(before, greaterThan(10));
    native.call('type', {
      'doc': doc,
      'page': 0,
      'line': 0,
      'text': line.text.replaceFirst('AB', 'CB'),
    });
    expect(inkIn(doc, over), closeTo(before, before * 0.3));
  });
}
