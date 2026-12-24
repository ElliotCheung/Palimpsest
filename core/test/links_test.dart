// What goes along when words go elsewhere: the links over them, what links
// and the contents lead to, the lines drawn under them, what a reader marked,
// and the notes they call for. On the made-up paper testdata/links.pdf,
// through the same binding the app uses (see engine_test.dart for what it
// needs).
import 'dart:convert';
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

/// A made-up file open in the engine, and what is seen of it there.
class _Paper {
  final PalimpsestNative native;
  final int doc;
  _Paper(this.native, this.doc);

  int get pages => DocInfo.fromJson(native.call('info', {'doc': doc})).pages;

  PageModel read(int page) => PageModel.fromJson(
    native.call('model', {'doc': doc, 'page': page, 'carets': true}),
  );

  /// Page, line and text of the paragraph that starts with [words].
  (int, int, String) find(String words) {
    for (var page = 0; page < pages; page++) {
      for (final para in read(page).paras) {
        if (!para.text.startsWith(words)) continue;
        final line = para.lines.first;
        final whole = native.call('paragraph', {
          'doc': doc,
          'page': page,
          'line': line,
        });
        return (page, line, (whole['para'] as Json)['text'] as String);
      }
    }
    throw StateError('No paragraph starts with "$words"');
  }

  Json ask(String op, String words, Map<String, dynamic> more) {
    final (page, line, _) = find(words);
    return native.call(op, {'doc': doc, 'page': page, 'line': line, ...more});
  }

  /// In the paragraph that starts with [words], [from] gives way to [to].
  Json replace(String words, String from, String to) {
    final (_, _, text) = find(words);
    expect(text, contains(from));
    return ask('type', words, {'text': text.replaceFirst(from, to)});
  }

  Json undo() => native.call('undo', {'doc': doc});

  List<PageLink> linksOf(int page) => [
    for (final l
        in native.call('links', {'doc': doc, 'page': page})['links'] as List)
      PageLink.fromJson(l as Json),
  ];

  /// The letters of [page] in [box], as one word.
  String under(int page, Box box) => [
    for (final line in read(page).lines)
      if (_middle(line.quad.bounds).$2 case final y
          when y > box.top && y < box.bottom)
        for (var i = 0; i < line.text.length; i++)
          if (line.quad.bounds.left + (line.carets[i] + line.carets[i + 1]) / 2
              case final x when x > box.left && x < box.right)
            if (line.text[i] != ' ') line.text[i],
  ].join();

  /// The start of the line that stands next under a place: it is what
  /// somebody sees who is led there.
  String ledTo(int? page, double y) {
    if (page == null || page < 0) return 'nowhere';
    final lines = [
      for (final line in read(page).lines)
        if (_middle(line.quad.bounds).$2 > y) line,
    ]..sort((a, b) => a.quad.bounds.top.compareTo(b.quad.bounds.top));
    return lines.isEmpty ? 'nothing' : _start(lines.first.text);
  }

  static String _start(String text) =>
      text.substring(0, text.length.clamp(0, 12));

  /// The words of every link and what they lead to; one that is broken over
  /// the end of a line, or of a page, counts as one.
  List<(String, String)> get cited {
    final out = <(String, String)>[];
    for (var page = 0; page < pages; page++) {
      final links = linksOf(page);
      for (final l in links) {
        final words = under(page, l.box), to = l.uri ?? ledTo(l.page, l.y);
        final last = out.lastOrNull;
        if (last != null &&
            last.$2 == to &&
            const {
              "miller's daughter",
              'The notes of the mill',
            }.any((whole) => whole.replaceAll(' ', '') == last.$1 + words)) {
          out.last = (last.$1 + words, to);
        } else {
          out.add((words, to));
        }
      }
    }
    return out..sort((a, b) => '$a'.compareTo('$b'));
  }

  /// Every link as the file holds it: its page, its box and what it leads to.
  List<String> get boxes => [
    for (var page = 0; page < pages; page++)
      for (final l in linksOf(page))
        '$page ${l.box.left} ${l.box.top} ${l.box.right} ${l.box.bottom} '
            '-> ${l.uri ?? '${l.page} ${l.y}'}',
  ];

  List<OutlineItem> get contents => [
    for (final o in native.call('outline', {'doc': doc})['outline'] as List)
      OutlineItem.fromJson(o as Json),
  ];

  /// Each entry of the contents and the line it leads to.
  List<(String, String)> get chapters => [
    for (final o in contents) (o.title, ledTo(o.page, o.y)),
  ];

  /// The page and the line that hold [words].
  (int, PageLine) lineWith(String words) {
    for (var page = 0; page < pages; page++) {
      for (final line in read(page).lines) {
        if (line.text.contains(words)) return (page, line);
      }
    }
    throw StateError('No line holds "$words"');
  }

  /// Whether a thin line is drawn under [words], which stand in one line:
  /// along all of them, and no further.
  bool underlined(String words) {
    final (page, line) = lineWith(words);
    final from = line.text.indexOf(words);
    return ruledUnder(page, line, from, from + words.length);
  }

  /// The same for the letters of a line from [from] up to [to]; [further]:
  /// whether it goes on past them is not asked.
  bool ruledUnder(
    int page,
    PageLine line,
    int from,
    int to, {
    bool further = false,
  }) {
    final box = line.quad.bounds;
    return ruled(
      page,
      box.left + line.carets[from],
      box.left + line.carets[to],
      box.bottom - 2,
      box.bottom + 2,
      further: further,
    );
  }

  /// Whether the letters of a line from [from] up to [to] lie on yellow, as a
  /// reader's marker leaves it, and the words beside them do not. (Its ends
  /// are round, and reach a little past the letters.)
  bool marked(int page, PageLine line, int from, int to) {
    const scale = 6.0, beside = 14.0;
    final box = line.quad.bounds;
    final left = box.left + line.carets[from],
        right = box.left + line.carets[to];
    final middle = (box.top + box.bottom) / 2;
    final seen = native.render(
      doc: doc,
      page: page,
      scale: scale,
      clip: [left - beside, middle - 1, right + beside, middle + 1],
    )!;
    // How much of a stretch is white: that has blue in it, yellow and ink
    // have not.
    int white(double from, double to) {
      final row = seen.height ~/ 2 * seen.width;
      var n = 0;
      for (var x = from; x < to; x += 0.5) {
        final at = row + ((x - left + beside) * scale).round();
        if (seen.rgba[at * 4 + 2] > 220) n++;
      }
      return n;
    }

    return white(left + 0.7, right - 0.7) == 0 &&
        white(left - beside + 1, left - 3) > 4 &&
        white(right + 3, right + beside - 1) > 4;
  }

  /// Whether a line is drawn from [left] to [right], somewhere between
  /// [top] and [bottom], and white is left and right of it.
  bool ruled(
    int page,
    double left,
    double right,
    double top,
    double bottom, {
    bool further = false,
  }) {
    const scale = 6.0;
    final seen = native.render(
      doc: doc,
      page: page,
      scale: scale,
      clip: [left - 2, top, right + 2, bottom],
    )!;
    bool dark(int row, double x) {
      final at = (row * seen.width + ((x - left + 2) * scale).round()) * 4;
      return seen.rgba[at] < 160;
    }

    for (var row = 0; row < seen.height; row++) {
      var all = further || !dark(row, left - 1.2) && !dark(row, right + 1.2);
      for (var x = left + 0.5; all && x < right - 0.5; x += 0.5) {
        all = dark(row, x);
      }
      if (all) return true;
    }
    return false;
  }

  static (double, double) _middle(Box b) =>
      ((b.left + b.right) / 2, (b.top + b.bottom) / 2);
}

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

  _Paper open(String path) {
    final info = DocInfo.fromJson(native.call('open', {'path': path}));
    opened.add(info.doc);
    return _Paper(native, info.doc);
  }

  _Paper paper() => open(data('links.pdf'));

  /// Words that take up some lines.
  String more(int times) =>
      List.filled(times, 'and a lamp and a chair and a blanket').join(' ');

  group('a link goes with its words', () {
    test('onto the next pages and back, leading where it led', () {
      final doc = paper();
      final cited = doc.cited, boxes = doc.boxes;
      expect(cited, [
        ('1', '1 Give or ta'),
        ('1Theknock', '1 The knock'),
        ('2', '2 It was one'),
        ('2Theriver', '2 The river'),
        ('3Thebook', '3 The book'),
        ('References', 'References'),
        ('Thenotesofthemill', '[4]'),
        ('[2]', '[2]'),
        ('[2]', '[2]'),
        ('[2]', '[2]'),
        ('[3]', '[3]'),
        ('[4]', '[4]'),
        ('http://example.com/mill', 'http://example.com/mill'),
        ("miller'sdaughter", '[1]'),
        ('part3', '3 The book'),
      ]);
      // The clerk is asked about on page 2; the lines before that one push it
      // down, and what does not fit goes on to page 3 and 4.
      final (at, was) = doc.lineWith('The clerk [2]');
      expect(at, 1);
      for (final times in [2, 3, 4, 7]) {
        final r = doc.replace(
          'We went to look',
          'a clock and a cushion',
          'a clock ${more(times)} and a cushion',
        );
        expect(leadsMoved(r), isTrue, reason: '$times');
        expect(doc.cited, cited, reason: '$times');
        expect(
          doc.lineWith('The clerk [2]').$2.quad.bounds.top,
          greaterThan(was.quad.bounds.top),
        );
        doc.undo();
        expect(doc.boxes, boxes, reason: '$times undone');
      }
    });

    test('broken over the end of a line it is two boxes, then one again', () {
      final doc = paper();

      /// The words of each link that lies over some of [whole], box by box.
      List<String> over(String whole) => [
        for (var page = 0; page < doc.pages; page++)
          for (final l in doc.linksOf(page))
            if (doc.under(page, l.box) case final words
                when words.length > 3 && whole.contains(words))
              words,
      ];
      final cited = doc.cited;
      // LaTeX broke it here.
      expect(over("miller'sdaughter"), ["miller's", 'daughter']);
      doc.ask('shape', 'A mill makes', {'right': 330});
      expect(over("miller'sdaughter"), ["miller'sdaughter"]);
      expect(doc.cited, cited);
      // And one that stood in one line is broken when that becomes too short.
      expect(over('Thenotesofthemill'), ['Thenotesofthemill']);
      doc.ask('shape', 'All that we know', {'right': 120});
      final parts = over('Thenotesofthemill');
      expect(parts.length, 2);
      expect(parts.join(), 'Thenotesofthemill');
      expect(doc.cited, cited);
    });

    test('what is typed into it is of it, what is typed beside it is not', () {
      final doc = paper();
      final cited = doc.cited;
      List<String> clerk() => [
        for (final (words, to) in doc.cited)
          if (to == '[2]') words,
      ];
      doc.replace(
        'It is not the wheel',
        'clerk [2] thought',
        'clerk [2, 3] thought',
      );
      expect(clerk(), ['[2,3]', '[2]', '[2]']);
      doc.undo();
      // A second one put before it, or after it, is no part of it.
      doc.replace(
        'It is not the wheel',
        'clerk [2] thought',
        'clerk [3], [2] thought',
      );
      expect(clerk(), ['[2]', '[2]', '[2]']);
      doc.undo();
      doc.replace(
        'It is not the wheel',
        'clerk [2] thought',
        'clerk [2] [3] thought',
      );
      expect(clerk(), ['[2]', '[2]', '[2]']);
      doc.undo();
      expect(doc.cited, cited);
      // Its words are gone, and so is it.
      doc.replace('It is not the wheel', 'clerk [2] thought', 'clerk thought');
      expect(clerk(), ['[2]', '[2]']);
      doc.undo();
      doc.ask('type', 'It is not the wheel', {'text': ''});
      expect(clerk(), ['[2]', '[2]']);
      expect(doc.cited.where((c) => c.$1 == '[3]'), isEmpty);
      doc.undo();
      expect(doc.cited, cited);
    });

    test('it goes with a line and a block that are moved, or taken out', () {
      final doc = paper();
      final (page, line) = doc.lineWith('The clerk [2]');
      PageLink clerk() => doc
          .linksOf(page)
          .firstWhere(
            (l) =>
                doc.under(page, l.box) == '[2]' &&
                (l.box.top - doc.lineWith('The clerk [2]').$2.quad.bounds.top)
                        .abs() <
                    4,
          );
      final was = clerk().box, count = doc.linksOf(page).length;
      native.call('move', {
        'doc': doc.doc,
        'page': page,
        'lines': [line.line],
        'dx': 6,
        'dy': -2,
      });
      final now = clerk().box;
      expect(now.left, closeTo(was.left + 6, 0.05));
      expect(now.top, closeTo(was.top - 2, 0.05));
      native.call('remove', {
        'doc': doc.doc,
        'page': page,
        'lines': [doc.lineWith('The clerk [2]').$2.line],
      });
      expect(doc.linksOf(page).length, count - 1);
    });

    test('one over a picture goes with the picture', () {
      final path = p.join(tmp.path, 'picture.pdf');
      writePage(
        path,
        [(40, 360, 'The mill from the other bank.')],
        picture: (100, 200, 80, 60),
        links: [(98, 198, 182, 262)],
      );
      final doc = open(path);
      List<double> box() {
        final b = doc.linksOf(0).single.box;
        return [b.left, b.top, b.right, b.bottom];
      }

      expect(box(), [98, 138, 182, 202]);
      Json ask(String op, Map<String, dynamic> more) =>
          native.call(op, {'doc': doc.doc, 'page': 0, ...more});
      ask('move', {
        'drawings': [0],
        'dx': 10,
        'dy': 20,
      });
      expect(box(), [108, 158, 192, 222]);
      // Twice as large, it is as much larger.
      ask('place', {
        'drawing': 0,
        'box': [20, 100, 180, 220],
      });
      expect(box(), [16, 96, 184, 224]);
      ask('remove', {
        'drawings': [0],
      });
      expect(doc.linksOf(0), isEmpty);
      for (var i = 0; i < 3; i++) {
        doc.undo();
      }
      expect(box(), [98, 138, 182, 202]);
    });
  });

  group('what is led to goes along', () {
    test('contents and links lead to a heading where that stands now', () {
      final doc = paper();
      final chapters = doc.chapters;
      expect(chapters, [
        ('1 The knock', '1 The knock'),
        ('2 The river', '2 The river'),
        ('3 The book', '3 The book'),
        ('References', 'References'),
      ]);
      final before = doc.contents;
      final r = doc.replace(
        'We went to look',
        'a clock and a cushion',
        'a clock ${more(3)} and a cushion',
      );
      expect(leadsMoved(r), isTrue);
      expect(doc.chapters, chapters);
      final river = doc.contents[1];
      expect((river.page, river.y), isNot((before[1].page, before[1].y)));
      // It is told of a step back too, which leads all to where it was.
      expect(leadsMoved(doc.undo()), isTrue);
      expect(
        [for (final o in doc.contents) (o.page, o.y)],
        [for (final o in before) (o.page, o.y)],
      );
      expect(leadsMoved(native.call('redo', {'doc': doc.doc})), isTrue);
      expect(doc.chapters, chapters);
    });

    test('a citation leads to its entry, wherever the list is pushed', () {
      final doc = paper();
      final cited = doc.cited;
      doc.replace(
        "The miller's daughter. A",
        'A tune for the wheel',
        'A tune ${more(3)} for the wheel',
      );
      expect(doc.cited, cited);
      expect(doc.lineWith('The town clerk').$1, 3);
      // Also when room is found by bringing things closer together: the place
      // over the heading is not left over the words before it.
      doc.undo();
      for (final right in [300, 280, 260]) {
        doc.ask('shape', 'Whoever wants to hear', {'right': right});
        expect(doc.chapters.map((c) => c.$1), doc.chapters.map((c) => c.$2));
      }
      expect(doc.cited, cited);
    });

    test('where a change moves nothing that is led to, it says nothing', () {
      final doc = paper();
      final r = doc.replace('A mill makes', 'two sounds', 'three sounds');
      expect(leadsMoved(r), isFalse);
      expect(r.containsKey('leads'), isFalse);
    });
  });

  /// The parts of [whole] in the lines it stands in: of each its page, its
  /// line, and where in that it starts.
  List<(int, PageLine, int, String)> partsOf(_Paper doc, String whole) {
    final lines = [
      for (var page = 0; page < doc.pages; page++)
        for (final line in doc.read(page).lines) (page, line),
    ];
    for (final (i, (page, line)) in lines.indexed) {
      final words = _started(line.text, whole);
      if (words == '') continue;
      final out = [(page, line, line.text.lastIndexOf(words), words)];
      var left = whole.substring(words.length).trimLeft();
      // It goes on in the next line, which may be on the next page: notes
      // and a number stand between the two.
      for (final (on, next) in lines.skip(i + 1)) {
        if (left == '') return out;
        final more = next.text.startsWith(left)
            ? left
            : left.startsWith('${next.text} ')
            ? next.text
            : '';
        if (more == '') continue;
        out.add((on, next, 0, more));
        left = left.substring(more.length).trimLeft();
      }
      // Else that line ended with its first word by chance.
    }
    throw StateError('No lines hold "$whole"');
  }

  group('a line under words goes with them', () {
    const whole = 'asked it to be quiet, which it was not';

    test('to the next page, broken where they are', () {
      final doc = paper();
      expect(doc.underlined('the dots are not in time with'), isTrue);
      expect(doc.underlined('the tune'), isTrue);
      expect(doc.underlined('which has worried'), isFalse);
      final (page, _) = doc.lineWith('asked it to be');
      final ends = <String>{};
      for (var times = 1; times < 14; times++) {
        doc.replace(
          'The peg would',
          'In a dry summer',
          'In a dry summer ${more(times)}',
        );
        // Each of the lines they stand in now has its own.
        final parts = partsOf(doc, whole);
        for (final (on, line, from, words) in parts) {
          expect(
            doc.ruledUnder(on, line, from, from + words.length),
            isTrue,
            reason: '$times: $words',
          );
        }
        ends.add([for (final part in parts) part.$1].join(' '));
        doc.undo();
        expect(doc.lineWith('asked it to be').$1, page);
        expect(doc.underlined('asked it to be'), isTrue);
      }
      // In one line or two of their page, on either side of its end, and on
      // the next.
      expect(ends, {'1', '1 1', '1 2', '2'});
    });

    test('as long as they are, when some are typed in or taken out', () {
      final doc = paper();
      doc.replace('A mill makes', 'the dots are not', 'the dots here are not');
      expect(doc.underlined('the dots here are not in time'), isTrue);
      // Words typed in front of them that begin as they do are not of them.
      doc.undo();
      doc.replace('A mill makes', 'and the dots', 'and then the dots');
      expect(doc.underlined('the dots are not in time'), isTrue);
      expect(doc.underlined('then the dots are not in time'), isFalse);
      // The last of them gone, it ends with the word before that and not with
      // the space between the two.
      doc.undo();
      doc.replace('A mill makes', 'with the tune, which', 'with the which');
      final (page, line, from, words) = partsOf(
        doc,
        'the dots are not in time with the',
      ).last;
      expect(doc.ruledUnder(page, line, from, from + words.length), isTrue);
    });

    test('not to the words before them, wherever a line ends', () {
      final doc = paper();
      var apart = 0;
      for (var times = 1; times < 24; times++) {
        doc.replace(
          'The peg would',
          'and asked it to be',
          'and ${'anvil ' * times}asked it to be',
        );
        for (var page = 0; page < doc.pages; page++) {
          final lines = doc.read(page).lines;
          for (final (i, line) in lines.indexed) {
            if (!line.text.contains('anvil')) continue;
            final from = line.text.lastIndexOf('anvil');
            expect(
              doc.ruledUnder(page, line, from, from + 5, further: true),
              isFalse,
              reason: '$times: ${line.text}',
            );
            if (line.text.endsWith('anvil') &&
                i + 1 < lines.length &&
                lines[i + 1].text.startsWith('asked')) {
              apart++;
            }
          }
        }
        for (final (on, line, from, words) in partsOf(doc, whole)) {
          expect(doc.ruledUnder(on, line, from, from + words.length), isTrue);
        }
        doc.undo();
      }
      expect(apart, greaterThan(0));
    });

    test('and back again, when there is room for their line', () {
      final doc = paper();
      // Pushed on by the text before them, and not by undoing that, but by
      // taking its words out.
      for (final (first, was) in [
        ('It is not the wheel', 'as long as it is wet'),
        ('The peg would', 'In a dry summer'),
      ]) {
        doc.replace(first, was, '$was ${more(13)}');
        expect(partsOf(doc, whole).map((part) => part.$1).toSet(), {2});
        doc.replace(first, '$was ${more(13)}', was);
        final parts = partsOf(doc, whole);
        expect(parts.map((part) => part.$1).toSet(), {1}, reason: first);
        for (final (on, line, from, words) in parts) {
          expect(doc.ruledUnder(on, line, from, from + words.length), isTrue);
        }
      }
    });
  });

  group('what a reader marked goes with the words', () {
    const whole = 'to the width of a thumb';

    /// How many highlights the file has, and how often their comment, as
    /// another program would read it.
    (int, int) held(_Paper doc) {
      final path = p.join(tmp.path, 'marked.pdf');
      native.call('save', {'doc': doc.doc, 'path': path, 'copy': true});
      final bytes = latin1.decode(File(path).readAsBytesSync());
      return (
        RegExp(r'/Subtype\s*/Highlight').allMatches(bytes).length,
        'Whose thumb?'.allMatches(bytes).length,
      );
    }

    void expectMarked(_Paper doc, List<(int, PageLine, int, String)> parts) {
      for (final (page, line, from, words) in parts) {
        expect(
          doc.marked(page, line, from, from + words.length),
          isTrue,
          reason: 'page $page: $words',
        );
      }
    }

    test('to the next page, in two where the page ends between them', () {
      final doc = paper();
      final was = partsOf(doc, whole);
      expectMarked(doc, was);
      expect(held(doc), (1, 1));
      final ends = <String>{};
      for (var times = 1; times < 14; times++) {
        doc.replace(
          'How high the water',
          'the water was',
          'the water ${'and the mud ' * times}was',
        );
        final parts = partsOf(doc, whole);
        expectMarked(doc, parts);
        final pages = {for (final part in parts) part.$1};
        ends.add(pages.join(' '));
        // One mark lies on one page only. The comment stays with the first.
        expect(held(doc), (pages.length, 1), reason: '$times');
        doc.undo();
      }
      expect(ends, containsAll(['1', '2']));
      expectMarked(doc, partsOf(doc, whole));
      expect(held(doc), (1, 1));
    });

    test('in the order they are read, over two paragraphs too', () {
      final doc = paper();
      // Room for both on one page.
      final (_, _, peg) = doc.find('The peg would');
      final from = peg.indexOf('In a dry summer'), to = peg.indexOf('In a wet');
      doc.replace('The peg would', peg.substring(from, to), '');
      final (_, _, text) = doc.find('How high the water');
      doc.ask('split', 'How high the water', {'at': text.indexOf('a thumb')});
      doc.ask('shape', 'a thumb', {'right': 250.0});
      for (final words in ['to the width of', 'a thumb']) {
        final (page, line) = doc.lineWith(words);
        final from = line.text.indexOf(words);
        expect(
          doc.marked(page, line, from, from + words.length),
          isTrue,
          reason: words,
        );
      }
      expect(held(doc), (1, 1));
      // Programs that show marked words by themselves go by the file's order.
      final file = File(p.join(tmp.path, 'marked.pdf')).readAsBytesSync();
      final corners = RegExp(
        r'/QuadPoints\s*\[([^\]]*)',
      ).firstMatch(latin1.decode(file))![1]!;
      final all = [for (final n in corners.trim().split(' ')) double.parse(n)];
      expect(all, hasLength(16));
      expect(all[1], greaterThan(all[9]));
    });

    test('it is gone with all of them, and is there again with them', () {
      final doc = paper();
      doc.replace('How high the water', 'book $whole, and', 'book, and');
      expect(held(doc).$1, 0);
      doc.undo();
      expectMarked(doc, partsOf(doc, whole));
      expect(held(doc), (1, 1));
    });

    /// The paper as another file: [make] gets the number of the highlight and
    /// the list of page 2, and says what the lists of pages 2 and 3 are, and
    /// what other objects there are, from number 900 on. (The file's table of
    /// objects holds no more then, and the engine makes a new one.)
    _Paper odd((String, String, List<String>) Function(String, String) make) {
      final file = latin1.decode(File(data('links.pdf')).readAsBytesSync());
      final mark = RegExp(
        r'\n(\d+) 0 obj\n<<[^\n]*/Highlight',
      ).firstMatch(file);
      final lists = [...RegExp(r'/Annots \[([^\]]*)\]').allMatches(file)];
      final (second, third, more) = make(mark![1]!, lists[1][1]!);
      final path = p.join(tmp.path, 'odd${more.length}.pdf');
      File(path).writeAsBytesSync(
        latin1.encode(
          file
              .replaceRange(lists[2].start, lists[2].end, '/Annots $third')
              .replaceRange(lists[1].start, lists[1].end, '/Annots $second')
              .replaceFirst('\nxref\n', '''

${[for (final (i, one) in more.indexed) '${900 + i} 0 obj\n$one\nendobj'].join('\n')}
xref
'''),
        ),
      );
      return open(path);
    }

    String answer(String to) =>
        '<< /Type /Annot /Subtype /Text /Rect [320 171 338 189] /F 2 '
        '/IRT $to 0 R /Contents (And then?) >>';

    test('with all the answers to its comment, and those to them', () {
      const talk = 300;
      final doc = odd(
        (mark, own) => (
          '[$own ${[for (var i = 0; i < talk; i++) '${900 + i} 0 R'].join(' ')}]',
          '[]',
          [for (var i = 0; i < talk; i++) answer(i == 0 ? mark : '${899 + i}')],
        ),
      );

      /// How many answers the file has, and how many things lie on each page.
      (int, List<int>) said() {
        final path = p.join(tmp.path, 'said.pdf');
        native.call('save', {'doc': doc.doc, 'path': path, 'copy': true});
        final file = latin1.decode(File(path).readAsBytesSync());
        return (
          'And then?'.allMatches(file).length,
          [
            for (final list in RegExp(r'/Annots\s*\[([^\]]*)').allMatches(file))
              ' R'.allMatches(list[1]!).length,
          ],
        );
      }

      final (_, was) = said();
      expect(was[1], greaterThan(talk));
      doc.replace('How high the water', 'the water', 'the water ${more(9)}');
      expect(partsOf(doc, whole).single.$1, 2);
      expectMarked(doc, partsOf(doc, whole));
      final (all, now) = said();
      expect(all, talk);
      expect(now[1], lessThan(10));
      expect(now[2], greaterThan(talk));
      doc.undo();
      expect(said().$2, was);
      doc.replace('How high the water', 'book $whole, and', 'book, and');
      expect(said().$1, 0);
    });

    test('and in a damaged file, where two pages have one list of them', () {
      final doc = odd(
        (mark, own) =>
            ('900 0 R', '900 0 R', ['[$mark 0 R 901 0 R]', answer(mark)]),
      );
      final (page, line) = doc.lineWith('width of a thumb');
      expect(page, 1);
      doc.replace('How high the water', 'the water', 'the water ${more(9)}');
      expect(partsOf(doc, whole).map((part) => part.$1).toSet(), {2});
      doc.undo();
      final (again, back) = doc.lineWith('width of a thumb');
      expect(again, page);
      expect(back.quad.bounds.top, line.quad.bounds.top);
    });
  });

  group('a note goes with its mark', () {
    (int, int) places(_Paper doc, String mark, String note) =>
        (doc.lineWith(mark).$1, doc.lineWith(note).$1);

    test('to the foot of the next page, with the line over it', () {
      final doc = paper();
      const first = ('hundred times,1', '1 Give or take');
      const second = ('the school.2', '2 It was one of');
      expect(places(doc, first.$1, first.$2), (0, 0));
      expect(places(doc, second.$1, second.$2), (1, 1));
      bool ruledOver(int page, String note) {
        final top = doc.lineWith(note).$2.quad.bounds.top;
        return doc.ruled(page, 48, 128, top - 6, top);
      }

      expect(ruledOver(0, first.$2), isTrue);
      final before = [
        for (var page = 0; page < doc.pages; page++)
          for (final l in doc.read(page).lines)
            (page, l.text, l.quad.bounds.top),
      ];
      doc.replace(
        'We went to look',
        'a clock and a cushion',
        'a clock ${more(6)} and a cushion',
      );
      // The mark went to page 2, and its note to the foot of that one.
      final (mark, note) = places(doc, 'times,1', first.$2);
      expect((mark, note), (1, 1));
      expect(ruledOver(1, first.$2), isTrue);
      // Page 1 has no note any more and no line for one: its text goes on
      // where that was.
      final last = doc
          .read(0)
          .lines
          .where((l) => l.text.length > 20)
          .last
          .quad
          .bounds;
      expect(last.bottom, greaterThan(350));
      expect(doc.ruled(0, 48, 128, 345, 356), isFalse);
      final other = places(doc, 'school.2', second.$2);
      expect(other.$1, other.$2);
      doc.undo();
      expect([
        for (var page = 0; page < doc.pages; page++)
          for (final l in doc.read(page).lines)
            (page, l.text, l.quad.bounds.top),
      ], before);
      expect(ruledOver(0, first.$2), isTrue);
    });
  });

  test('typed bit by bit, the pages are what they are when typed at once', () {
    final slow = paper(), fast = paper();
    List<(int, String, double, double)> all(_Paper doc) => [
      for (var page = 0; page < doc.pages; page++)
        for (final line in doc.read(page).lines)
          (
            page,
            line.text,
            line.quad.bounds.left.roundToDouble(),
            line.quad.bounds.top.roundToDouble(),
          ),
    ];
    String words(int count) => 'with a clock ${'so ' * count}and a cushion';
    // Each a change by itself; the mark of the first note moves on from line
    // to line, and then to the next page.
    const by = 7;
    final marks = <int>{};
    for (var n = by; n < 20 * by; n += by) {
      slow.replace('We went to look', words(n - by), words(n));
      if (n > by) fast.undo();
      fast.replace('We went to look', words(0), words(n));
      expect(all(slow), all(fast), reason: '$n words');
      final mark = slow.lineWith('times,1').$1;
      expect(slow.lineWith('1 Give or take').$1, mark);
      marks.add(mark);
    }
    expect(marks, {0, 1});
  });

  test('all of it is in the saved file', () {
    final doc = paper();
    doc.replace(
      'We went to look',
      'a clock and a cushion',
      'a clock ${more(4)} and a cushion',
    );
    final path = p.join(tmp.path, 'saved.pdf');
    native.call('save', {'doc': doc.doc, 'path': path, 'copy': true});
    final again = open(path);
    expect(again.boxes, doc.boxes);
    expect(again.cited, doc.cited);
    expect(
      [for (final o in again.contents) (o.title, o.page, o.y)],
      [for (final o in doc.contents) (o.title, o.page, o.y)],
    );
  });
}

/// The words that [line] has of [text], from its first one on: all of them,
/// or as many as the line goes on to its end. Nothing when it has none.
String _started(String line, String text) {
  if (line.contains(text)) return text;
  final words = text.split(' ');
  for (var count = words.length - 1; count > 0; count--) {
    final part = words.take(count).join(' ');
    if (' $line'.endsWith(' $part')) return part;
  }
  return '';
}
