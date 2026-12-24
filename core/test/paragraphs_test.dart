// Paragraphs as the person makes them: another width or height, two of one
// and one of two, and text that runs from page to page. On the made-up book
// testdata/pages.pdf, the list testdata/list.pdf and the other samples,
// through the same binding the app uses (see engine_test.dart for what it
// needs).
import 'dart:io';
import 'dart:math';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

/// A paragraph, and the line of a page it is asked for by.
typedef Found = ({int page, int line, PagePara para});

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

  int openFile(String path) {
    final info = DocInfo.fromJson(native.call('open', {'path': path}));
    opened.add(info.doc);
    return info.doc;
  }

  int open(String name) => openFile(data(name));

  int pages(int doc) =>
      DocInfo.fromJson(native.call('info', {'doc': doc})).pages;

  PageModel read(int doc, int page) => PageModel.fromJson(
    native.call('model', {'doc': doc, 'page': page, 'carets': true}),
  );

  /// The paragraph line [line] of [page] is of, over all its pages.
  PagePara whole(int doc, int page, int line) => PagePara.fromJson(
    native.call('paragraph', {'doc': doc, 'page': page, 'line': line})['para']
        as Json,
  );

  /// The paragraph that starts with [words].
  Found find(int doc, String words) {
    for (var page = 0; page < pages(doc); page++) {
      for (final para in read(doc, page).paras) {
        if (!para.text.startsWith(words)) continue;
        final line = para.lines.first;
        return (page: page, line: line, para: whole(doc, page, line));
      }
    }
    throw StateError('No paragraph starts with "$words"');
  }

  ParaChange change(
    String op,
    int doc,
    Found at, [
    Map<String, dynamic> more = const {},
  ]) => ParaChange.fromJson(
    native.call(op, {'doc': doc, 'page': at.page, 'line': at.line, ...more}),
  );

  Json type(int doc, Found at, String text) => native.call('type', {
    'doc': doc,
    'page': at.page,
    'line': at.line,
    'text': text,
  });

  List<String> steps(int doc) =>
      (native.call('history', {'doc': doc})['steps'] as List).cast<String>();

  /// Every line of the file: its page, its text and where it stands.
  List<(int, String, double, double)> everything(int doc) => [
    for (var page = 0; page < pages(doc); page++)
      for (final l in read(doc, page).lines)
        (page, l.text, l.quad.bounds.left, l.quad.bounds.top),
  ];

  /// Every paragraph of the file as it reads, over the ends of its pages, in
  /// the order of the alphabet: where one stands on its page is not asked.
  List<String> paragraphs(int doc) {
    final out = <String>[];
    final seen = <(int, int)>{};
    for (var page = 0; page < pages(doc); page++) {
      for (final para in read(doc, page).paras) {
        if (seen.contains((page, para.lines.first))) continue;
        final all = whole(doc, page, para.lines.first);
        for (final (slot, line) in all.lines.indexed) {
          seen.add((all.pages[slot], line));
        }
        out.add(all.text);
      }
    }
    return out..sort();
  }

  /// The lines of a paragraph as they stand.
  List<PageLine> linesOf(int doc, PagePara para) => [
    for (final (slot, line) in para.lines.indexed)
      read(doc, para.pages[slot]).lines[line],
  ];

  /// What stands on every page of the book whatever its text does: its
  /// running heads, its notes and its numbers.
  List<(int, String, double, double)> still(int doc) => [
    for (final line in everything(doc))
      if (line.$2 == 'The Mill and the River' ||
          line.$2.startsWith('1 It was a peg') ||
          line.$2 == 'box of its own.' ||
          RegExp(r'^\d$').hasMatch(line.$2))
        line,
  ];

  /// The words each number of a list stands beside, page after page.
  Map<String, String> numbered(int doc) {
    final out = <String, String>{};
    for (var page = 0; page < pages(doc); page++) {
      final lines = read(doc, page).lines;
      for (final number in lines) {
        if (!RegExp(r'^\d\.$').hasMatch(number.text)) continue;
        final at = number.quad.bounds;
        final beside = lines.where((l) {
          final box = l.quad.bounds;
          return box.left > at.right && (box.bottom - at.bottom).abs() < 0.5;
        });
        out[number.text] = beside.map((l) => l.text).join(' | ');
      }
    }
    return out;
  }

  /// No line of the book's text stands lower than its pages are printed, nor
  /// on another.
  void expectClean(int doc) {
    for (var page = 0; page < pages(doc); page++) {
      final body = [
        for (final l in read(doc, page).lines)
          if (l.quad.bounds.top > 70 && l.quad.bounds.top < 340) l,
      ]..sort((a, b) => a.quad.bounds.top.compareTo(b.quad.bounds.top));
      for (var i = 1; i < body.length; i++) {
        expect(
          body[i].quad.bounds.top,
          greaterThan(body[i - 1].quad.bounds.bottom - 1.5),
          reason: 'page $page: ${body[i].text}',
        );
      }
      for (final l in read(doc, page).lines) {
        // (A line with slanted words in it is a little higher.)
        if (l.size == 10) {
          expect(l.quad.bounds.bottom, lessThan(373), reason: l.text);
        }
      }
    }
  }

  Matcher refuses(String code) =>
      throwsA(isA<EngineError>().having((e) => e.code, 'code', code));

  group('text that runs from page to page', () {
    test('a paragraph cut by the foot of a page is one with its rest', () {
      final doc = open('pages.pdf');
      final cut = find(doc, 'Most of what follows');
      expect(cut.para.pages, [0, 0, 1, 1, 1]);
      expect(cut.para.lines, [18, 19, 1, 2, 3]);
      expect(cut.para.text, contains('the people who live by the water'));
      expect(cut.para.text, endsWith('only a guess with its hat on.'));
      expect(cut.para.wraps, isTrue);
      expect(cut.para.fixed, isNull);
      // It stands in two places, each as wide as the column.
      expect(
        [for (final part in cut.para.parts) (part.page, part.from)],
        [(0, 0), (1, 2)],
      );
      for (final part in cut.para.parts) {
        expect(part.box.left, closeTo(48, 0.1));
        expect(part.box.right, closeTo(312, 0.1));
      }
      expect(cut.para.on(1).toList(), [(2, 1), (3, 2), (4, 3)]);
      expect(cut.para.partAt(1), 0);
      expect(cut.para.partAt(2), 1);
      // Asked for by one of its lines on the next page, it is the same.
      expect(whole(doc, 1, 2).text, cut.para.text);
      // The page by itself has what stands on it.
      expect(
        read(doc, 1).paras[1].text,
        startsWith('by the water, and where those said nothing'),
      );
      // One that ends on its page does not go on.
      expect(find(doc, 'The boats had names').para.pages.toSet(), {1});
    });

    test('words typed on one page push lines on to the next ones', () {
      final doc = open('pages.pdf');
      final before = everything(doc), stood = still(doc);
      final were = paragraphs(doc);
      final cut = find(doc, 'Most of what follows');
      final want = cut.para.text.replaceFirst(
        'I have asked the people',
        'I have asked the miller\'s daughter, who is ninety and does not '
            'suffer questions gladly, and her sister, who is older and '
            'suffers them less, and after them the people',
      );
      final r = type(doc, cut, want);
      expect(r['changed'], isTrue);
      final now = PagePara.fromJson(r['para'] as Json);
      expect(now.text, want);
      expect(now.pages, [0, 0, 1, 1, 1, 1, 1]);
      expect(find(doc, 'Most of what follows').para.text, want);
      // Two lines more on page 2 are two lines more than it has room for.
      final last = find(doc, 'He did not trust the river').para;
      expect(last.pages, [1, 1, 1, 1, 2, 2]);
      // And the cut paragraph of page 3 has two more lines on page 4.
      final clerk = find(doc, 'The clerk has heard').para;
      expect(clerk.pages, [2, 2, 2, 2, 3, 3, 3, 3]);
      expectClean(doc);
      // The heads, the note and the numbers did not move.
      expect(still(doc), stood);
      // Every other paragraph is what it was.
      expect(
        paragraphs(doc),
        [for (final text in were) text == cut.para.text ? want : text]..sort(),
      );
      // The title starts its page anew: nothing runs into it.
      expect(touchedPages(r), [0, 1, 2, 3]);
      expect(
        [
          for (final l in everything(doc))
            if (l.$1 == 4) l,
        ],
        [
          for (final l in before)
            if (l.$1 == 4) l,
        ],
      );

      // One step takes all of it back, on every page.
      expect(steps(doc), ['Edit text']);
      final undone = native.call('undo', {'doc': doc});
      expect(touchedPages(undone), [0, 1, 2, 3]);
      expect(everything(doc), before);
    });

    test('words taken out bring lines back from the next page', () {
      final doc = open('pages.pdf');
      final before = everything(doc), stood = still(doc);
      final were = paragraphs(doc);
      final book = find(doc, 'The miller kept a book');
      final from = book.para.text.indexOf('It says how many sacks'),
          to = book.para.text.indexOf('The clerk keeps it');
      final want =
          book.para.text.substring(0, from) + book.para.text.substring(to);
      expect(type(doc, book, want)['changed'], isTrue);
      expectClean(doc);
      expect(still(doc), stood);
      // The rest of the paragraph that was cut there is on the first page.
      final cut = find(doc, 'Most of what follows').para;
      expect(cut.pages, [0, 0, 0, 0, 0]);
      expect(cut.parts.length, 1);
      // So does one that started page 3, since page 2 had been full; but not
      // the title on page 5, over which nothing shows that it was.
      final wheel = find(doc, 'The wheel is a different matter').para;
      expect(wheel.pages.toSet(), {1, 2});
      expect(wheel.on(1).length, greaterThan(1));
      expect(
        read(doc, 4).lines.first.text,
        before.firstWhere((l) => l.$1 == 4).$2,
      );
      // Typed again, every page has the text it had. (A line may break at
      // another word than the one the book's printer chose.)
      expect(type(doc, book, book.para.text)['changed'], isTrue);
      expect(find(doc, 'Most of what follows').para.pages, [0, 0, 1, 1, 1]);
      expect(paragraphs(doc), were);
      expect(still(doc), stood);
      expectClean(doc);
      // And taken back, everything is where it was.
      native.call('undo', {'doc': doc});
      native.call('undo', {'doc': doc});
      expect(everything(doc), before);
    });

    test('for a line or two less, the next page is left as it is', () {
      final doc = open('pages.pdf');
      final before = everything(doc);
      final boats = find(doc, 'The boats had names');
      List<(int, String, double, double)> next() => [
        for (final line in everything(doc))
          if (line.$1 > 1) line,
      ];
      final had = next();
      final text = boats.para.text;
      Json without(String first, String then) => type(
        doc,
        boats,
        text.replaceRange(text.indexOf(first), text.indexOf(then), ''),
      );
      // Page 3 starts with a paragraph of its own: page 2 may end a little
      // higher than it did.
      for (final (lines, first, then) in [
        (1, 'and one that was always late', 'and one that had been painted'),
        (2, 'There was one that leaked', 'Of the men who rowed them'),
      ]) {
        final r = without(first, then);
        expect(
          PagePara.fromJson(r['para'] as Json).lines.length,
          boats.para.lines.length - lines,
        );
        expect(touchedPages(r), [1]);
        expect(next(), had);
        native.call('undo', {'doc': doc});
      }
      // Not much higher, though.
      final less = without('There was one that leaked', 'They were paid by');
      expect(touchedPages(less), containsAll([1, 2]));
      // (The third line has the mark of a note, and that has no room there.)
      final wheel = find(doc, 'The wheel is a different matter').para;
      expect(wheel.pages, [1, 1, 2, 2, 2]);
      expect(linesOf(doc, wheel)[2].text, contains('broke.1'));
      expectClean(doc);
      native.call('undo', {'doc': doc});
      expect(everything(doc), before);
    });

    test('a line on another page has the font and the colour it had', () {
      final doc = open('pages.pdf');
      // How much green ink there is on a page.
      int green(int page) {
        final pixels = native.render(doc: doc, page: page, scale: 2)!;
        var n = 0;
        for (var i = 0; i < pixels.rgba.length; i += 4) {
          final r = pixels.rgba[i], g = pixels.rgba[i + 1];
          if (g > r + 40) n++;
        }
        return n;
      }

      final had = green(1);
      expect(had, greaterThan(100));
      expect(green(2), 0);
      // The colour is one that only page 2 knows by its name, and the words
      // in it are the last on that page.
      final boats = find(doc, 'The boats had names');
      type(
        doc,
        boats,
        '${boats.para.text} The notes say of it that it was a good dog, and '
        'that it was a bad sailor, and they say no more of it than that, '
        'which is more than they say of the men.',
      );
      expect(find(doc, 'He did not trust').para.pages, [1, 1, 1, 1, 2, 2]);
      expect(green(1), 0);
      expect(green(2), closeTo(had, had * 0.1));
      // In a copy that is opened again as well.
      final copy = p.join(tmp.path, 'ink.pdf');
      native.call('save', {'doc': doc, 'path': copy, 'copy': true});
      final again = openFile(copy);
      final line = find(again, 'He did not trust').para;
      expect(line.pages, [1, 1, 1, 1, 2, 2]);
      expect(
        linesOf(again, line).map((l) => l.font).toSet(),
        linesOf(doc, line).map((l) => l.font).toSet(),
      );
    });

    test('the items of a list run on too, each beside its number', () {
      final doc = open('list.pdf');
      final before = everything(doc), were = paragraphs(doc);
      final beside = numbered(doc);
      expect(beside.keys, ['1.', '2.', '3.', '4.', '5.', '6.', '7.']);
      // The text before the list ends at the head of page 2, right over the
      // first number, which is no part of it.
      final text = find(doc, 'The list is kept');
      expect(text.para.pages, [0, 0, 0, 0, 0, 1]);
      expect(text.para.text, endsWith('the clerk wanted to go home.'));
      // An item that is cut by the foot of a page is one with its last line,
      // and stands as far in on the next page, where there are items only.
      final lamps = find(doc, 'Two lamps.');
      expect(lamps.para.pages, [1, 2]);
      expect(lamps.para.text, endsWith('again on the way home.'));
      for (final part in lamps.para.parts) {
        expect(part.box.left, closeTo(68, 0.1));
        expect(part.box.right, closeTo(312, 0.1));
      }

      // Two lines more over the list: its items go on, their numbers too.
      final longer = text.para.text.replaceFirst(
        'What comes first',
        'The buyer has asked about it since, more than once, and was told '
            'that there was none. What comes first',
      );
      expect(touchedPages(type(doc, text, longer)), [0, 1, 2]);
      expect(find(doc, 'The list is kept').para.pages, [0, 0, 0, 0, 0, 1, 1]);
      expect(find(doc, 'One rope').para.pages, [1, 1]);
      expect(find(doc, 'Two lamps.').para.pages, [2, 2]);
      String start(String text) => text.split(' ').take(2).join(' ');
      final starts = beside.values.map(start).toList();
      expect(numbered(doc).values.map(start), starts);
      expect(
        paragraphs(doc),
        [for (final one in were) one == text.para.text ? longer : one]..sort(),
      );
      // Typed in an item, it stays in its place and pushes on what follows.
      final wheel = find(doc, 'A wheel of oak');
      type(
        doc,
        wheel,
        '${wheel.para.text} It stands in the yard of the hall now, and the '
        'children sit on it.',
      );
      final now = find(doc, 'A wheel of oak').para;
      expect(now.lines.length, wheel.para.lines.length + 1);
      for (final l in linesOf(doc, now)) {
        expect(l.quad.bounds.left, closeTo(68, 0.1));
      }
      expect(numbered(doc).values.map(start), starts);

      native.call('undo', {'doc': doc});
      native.call('undo', {'doc': doc});
      expect(everything(doc), before);
    });

    test('where the last page is full, it says so and changes nothing', () {
      final doc = open('two-columns.pdf');
      final before = everything(doc);
      // The right column ends where nothing follows; what is under it is the
      // page's end.
      final last = find(doc, 'Logging-while-drilling tools measure the elec');
      final more = List.filled(60, 'and it goes on and on and on').join(' ');
      final longer = find(doc, 'A no-U-turn trajectory');
      expect(
        () => type(doc, longer, '${longer.para.text} $more'),
        refuses('no-room'),
      );
      expect(everything(doc), before);
      expect(steps(doc), isEmpty);
      expect(last.para.lines, isNotEmpty);
    });

    test('where pages further on are full, it says which one', () {
      final doc = open('list.pdf');
      final before = everything(doc);
      final first = find(doc, 'When the mill was sold');
      final says = throwsA(
        isA<EngineError>()
            .having((e) => e.code, 'code', 'no-room')
            .having(
              (e) => e.message,
              'message',
              'There is no room left for another line. The text after this '
                  'paragraph runs on to page 3, and that page is full.',
            ),
      );
      final more = List.filled(40, 'and it goes on').join(' ');
      expect(() => type(doc, first, '${first.para.text} $more'), says);
      expect(() => change('shape', doc, first, {'right': 110.0}), says);
      expect(everything(doc), before);
      expect(steps(doc), isEmpty);
    });

    test('a change meant for one page\'s part leaves the rest alone', () {
      // What an assistant suggests is about the page it read.
      final doc = open('pages.pdf');
      final cut = find(doc, 'Most of what follows');
      final part = read(doc, 1).paras[1];
      final r = native.call('type', {
        'doc': doc,
        'page': 1,
        'line': part.lines.first,
        'text': part.text.replaceFirst('its hat on', 'its coat and hat on'),
        'within': 'page',
      });
      expect(r['changed'], isTrue);
      expect(
        PagePara.fromJson(r['para'] as Json).text,
        cut.para.text.replaceFirst('its hat on', 'its coat and hat on'),
      );
      // A font for a word is counted from where the page's part starts.
      final now = read(doc, 1).paras[1];
      final from = now.text.indexOf('honest');
      native.call('style', {
        'doc': doc,
        'page': 1,
        'line': now.lines.first,
        'from': from,
        'to': from + 'honest'.length,
        'size': 12,
        'within': 'page',
      });
      final larger = [
        for (final l in read(doc, 1).lines)
          if (l.quad.bounds.height > 11.5) l.text,
      ];
      expect(larger.length, 1);
      expect(larger.single, contains('honest'));
    });
  });

  group('a block of another width or height', () {
    test('made narrower, its text sets itself again inside it', () {
      final doc = open('pages.pdf');
      final before = everything(doc), were = paragraphs(doc);
      final stood = still(doc);
      final boats = find(doc, 'The boats had names');
      final box = boats.para.parts.single.box;
      final r = change('shape', doc, boats, {'right': box.right - 60});
      expect(r.changed, isTrue);
      expect(r.note, isNull);
      expect(r.touches, isFalse);
      expect(r.para.text, boats.para.text);
      expect(r.para.lines.length, greaterThan(boats.para.lines.length));
      final to = r.para.parts.first.box;
      expect(to.left, closeTo(box.left, 0.1));
      expect(to.right, closeTo(box.right - 60, 0.1));
      final lines = linesOf(doc, r.para);
      for (final l in lines) {
        expect(l.quad.bounds.right, lessThan(to.right + 0.6), reason: l.text);
      }
      // It is still set to both edges, and set in at its start.
      for (final l in lines.take(lines.length - 1)) {
        expect(l.quad.bounds.right, closeTo(to.right, 0.6), reason: l.text);
      }
      expect(lines.first.quad.bounds.left, closeTo(62, 0.1));
      // As far apart as they were, its letters as large.
      for (var i = 1; i < lines.length; i++) {
        if (r.para.pages[i] != r.para.pages[i - 1]) continue;
        expect(
          lines[i].quad.bounds.top - lines[i - 1].quad.bounds.top,
          closeTo(13, 0.05),
        );
        expect(lines[i].size, closeTo(10, 0.01));
      }
      // The pages after it made room, and nothing else became another.
      expectClean(doc);
      expect(paragraphs(doc), were);
      expect(still(doc), stood);
      expect(steps(doc), ['Resize paragraph']);
      expect(touchedPages(native.call('undo', {'doc': doc})), r.touched);
      expect(everything(doc), before);
    });

    test('it keeps its shape when it is typed in, and in the saved file', () {
      final doc = open('pages.pdf');
      final boats = find(doc, 'The boats had names');
      final box = boats.para.parts.single.box;
      change('shape', doc, boats, {
        'left': box.left + 30,
        'right': box.right - 30,
      });
      final copy = p.join(tmp.path, 'shaped.pdf');
      native.call('save', {'doc': doc, 'path': copy, 'copy': true});
      for (final file in [doc, openFile(copy)]) {
        final now = find(file, 'The boats had names');
        expect(now.para.text, boats.para.text);
        final want = now.para.text.replaceFirst(
          'and one of them could whistle',
          'and one of them, whose name was Anton or perhaps August, could '
              'whistle',
        );
        final r = PagePara.fromJson(type(file, now, want)['para'] as Json);
        expect(r.text, want);
        expect(r.lines.length, now.para.lines.length + 1);
        for (final l in linesOf(file, r)) {
          expect(l.quad.bounds.left, greaterThan(box.left + 29.5));
          expect(l.quad.bounds.right, lessThan(box.right - 29.4));
        }
        expectClean(file);
      }
    });

    test('made higher, its lines stand further apart; its letters stay', () {
      final doc = open('pages.pdf');
      final were = paragraphs(doc);
      final boats = find(doc, 'The boats had names');
      final box = boats.para.parts.single.box;
      final had = linesOf(doc, boats.para);
      final r = change('shape', doc, boats, {'bottom': box.bottom + 35});
      expect(r.changed, isTrue);
      expect(r.note, isNull);
      final now = linesOf(doc, r.para);
      // Every line has the words it had.
      expect([for (final l in now) l.text], [for (final l in had) l.text]);
      expect(r.para.parts.single.box.bottom, closeTo(box.bottom + 35, 0.2));
      for (var i = 1; i < now.length; i++) {
        expect(
          now[i].quad.bounds.top - now[i - 1].quad.bounds.top,
          closeTo(13 + 35 / 7, 0.05),
        );
      }
      expect(paragraphs(doc), were);
      expectClean(doc);
      // Pushed together, they stop where the letters would touch.
      final tight = change('shape', doc, find(doc, 'The boats had names'), {
        'bottom': box.top + 12,
      });
      expect(
        tight.note,
        'The lines are as close together as the letters allow.',
      );
      final close = linesOf(doc, tight.para);
      for (var i = 1; i < close.length; i++) {
        expect(
          close[i].quad.bounds.top - close[i - 1].quad.bounds.top,
          closeTo(10, 0.05),
        );
      }
      expect(paragraphs(doc), were);
    });

    test('one that stands on two pages is as wide on both', () {
      final doc = open('pages.pdf');
      final were = paragraphs(doc), stood = still(doc);
      final cut = find(doc, 'Most of what follows');
      // Taken hold of by its part on the second page.
      final r = change(
        'shape',
        doc,
        (page: 1, line: 2, para: cut.para),
        {'right': 250.0},
      );
      expect(r.para.text, cut.para.text);
      expect([for (final part in r.para.parts) part.page], [0, 1]);
      for (final part in r.para.parts) {
        expect(part.box.right, closeTo(250, 0.2));
      }
      for (final l in linesOf(doc, r.para)) {
        expect(l.quad.bounds.right, lessThan(250.6), reason: l.text);
      }
      expectClean(doc);
      expect(paragraphs(doc), were);
      expect(still(doc), stood);
    });

    test('how high it is before a page ends says how much stands there', () {
      final doc = open('pages.pdf');
      final were = paragraphs(doc);
      final cut = find(doc, 'Most of what follows');
      final box = cut.para.parts.first.box;
      // One line less on the first page: it goes to the second.
      final r = change('shape', doc, cut, {'bottom': box.bottom - 13});
      expect(r.para.pages, [0, 1, 1, 1, 1]);
      expect(r.para.text, cut.para.text);
      expect(paragraphs(doc), were);
      expectClean(doc);
      // And back.
      final back = change('shape', doc, find(doc, 'Most of what follows'), {
        'bottom': box.bottom,
      });
      expect(back.para.pages, [0, 0, 1, 1, 1]);
    });

    test('it gets no narrower than a few letters, nor off the page', () {
      final doc = open('pages.pdf');
      final boats = find(doc, 'What he did after that');
      final box = boats.para.parts.single.box;
      final least = change('shape', doc, boats, {'right': box.left + 5});
      expect(least.para.parts.first.box.width, inInclusiveRange(39.9, 42));
      expect(least.para.text, boats.para.text);
      native.call('undo', {'doc': doc});
      final most = change('shape', doc, boats, {'right': 5000.0});
      expect(most.para.parts.single.box.right, lessThan(360.1));
      expect(most.para.lines.length, 2);
    });

    test('pulled over something else, it says that it stands on it', () {
      final doc = open('two-columns.pdf');
      final left = find(doc, 'The sampler draws two thousand');
      final r = change('shape', doc, left, {'right': 420.0});
      expect(r.changed, isTrue);
      expect(r.touches, isTrue);
      expect(r.para.text, left.para.text);
      expect(r.para.parts.first.box.right, closeTo(420, 0.2));
      // A paragraph over both columns keeps out of its own other part.
      native.call('undo', {'doc': doc});
      final both = find(doc, 'Different starts matter: chains');
      final over = both.para.parts.length > 1
          ? both
          : (
              page: 0,
              line: read(
                doc,
                0,
              ).paras.firstWhere((p) => p.split > 0).lines.first,
              para: both.para,
            );
      final wide = change('shape', doc, over, {'right': 420.0});
      expect(wide.note, contains('column beside it'));
      expect(wide.para.parts.first.box.right, lessThan(310.7));
    });

    test('what is a table or drawn as a picture keeps its shape', () {
      final doc = open('latex.pdf');
      final m = read(doc, 0);
      final row = m.lines.firstWhere((l) => l.text.startsWith('Sand'));
      final para = whole(doc, 0, row.line);
      expect(para.fixed, contains('as in a table'));
      expect(para.parts, isEmpty);
      final at = (page: 0, line: row.line, para: para);
      expect(() => change('shape', doc, at, {'right': 300}), refuses('locked'));
      expect(() => change('split', doc, at, {'at': 5}), refuses('locked'));
      expect(steps(doc), isEmpty);
    });
  });

  group('two of one, and one of two', () {
    test('split between two words, each reads by itself from then on', () {
      final doc = open('pages.pdf');
      final before = everything(doc), were = paragraphs(doc);
      final boats = find(doc, 'The boats had names');
      final at = boats.para.text.indexOf('Of the men who rowed');
      final r = change('split', doc, boats, {'at': at});
      expect(r.changed, isTrue);
      expect(r.at, 0);
      expect(r.first!.text, boats.para.text.substring(0, at).trimRight());
      expect(r.para.text, boats.para.text.substring(at));
      // The second starts as the paragraphs of this book do: set in.
      final first = linesOf(doc, r.first!), second = linesOf(doc, r.para);
      expect(second.first.quad.bounds.left, closeTo(62, 0.1));
      expect(second[1].quad.bounds.left, closeTo(48, 0.1));
      expect(
        second.first.quad.bounds.top - first.last.quad.bounds.top,
        closeTo(13, 0.05),
      );
      expectClean(doc);
      // So it is in the file as well, and the others are what they were.
      final want = [
        for (final text in were)
          if (text == boats.para.text) ...[
            text.substring(0, at).trimRight(),
            text.substring(at),
          ] else
            text,
      ]..sort();
      expect(paragraphs(doc), want);
      final copy = p.join(tmp.path, 'split.pdf');
      native.call('save', {'doc': doc, 'path': copy, 'copy': true});
      expect(paragraphs(openFile(copy)), want);

      expect(steps(doc), ['Split paragraph']);
      native.call('undo', {'doc': doc});
      expect(everything(doc), before);
    });

    test('split at the end of a line, the lines stay as they stand', () {
      final doc = open('pages.pdf');
      final boats = find(doc, 'The boats had names');
      final had = linesOf(doc, boats.para);
      // "Of the men who rowed them we hear less." ends a line.
      final at = boats.para.text.indexOf('They were paid');
      final r = change('split', doc, boats, {'at': at});
      expect(
        [for (final l in linesOf(doc, r.first!)) l.text],
        [for (final l in had.take(4)) l.text],
      );
      expect(r.para.text, startsWith('They were paid by the sack'));
    });

    test('joined, two read on as one, and split again they are two', () {
      final doc = open('pages.pdf');
      final were = paragraphs(doc);
      final river = find(doc, 'The river is not a large one');
      final boats = find(doc, 'The boats had names');
      final r = change('join', doc, river, {'with': 'next'});
      final text = '${river.para.text} ${boats.para.text}';
      expect(r.para.text, text);
      expect(r.at, text.indexOf('The boats had names'));
      expect(steps(doc), ['Join paragraphs']);
      expectClean(doc);
      expect(
        paragraphs(doc),
        [
          for (final one in were)
            if (one == river.para.text)
              text
            else if (one != boats.para.text)
              one,
        ]..sort(),
      );
      // From the second, it is the one before that it joins.
      native.call('undo', {'doc': doc});
      expect(paragraphs(doc), were);
      final back = change('join', doc, boats, {'with': 'previous'});
      expect(back.para.text, text);
      expect(back.at, r.at);
      // Split where they were joined, they are the two they were.
      final joined = find(doc, 'The river is not a large one');
      final two = change('split', doc, joined, {'at': back.at});
      expect(two.first!.text, river.para.text);
      expect(two.para.text, boats.para.text);
      expect(paragraphs(doc), were);
      expectClean(doc);
    });

    test('two on either side of a page\'s end are joined over it', () {
      final doc = open('pages.pdf');
      final were = paragraphs(doc), stood = still(doc);
      final trust = find(doc, 'He did not trust the river');
      final wheel = find(doc, 'The wheel is a different matter');
      expect((trust.page, wheel.page), (1, 2));
      final r = change('join', doc, trust, {'with': 'next'});
      final text = '${trust.para.text} ${wheel.para.text}';
      expect(r.para.text, text);
      expect(r.para.pages.toSet(), {1, 2});
      expect(
        paragraphs(doc),
        [
          for (final one in were)
            if (one == trust.para.text)
              text
            else if (one != wheel.para.text)
              one,
        ]..sort(),
      );
      expect(still(doc), stood);
      expectClean(doc);
    });

    test('what cannot be is refused in words, and nothing changes', () {
      final doc = open('pages.pdf');
      final before = everything(doc);
      final boats = find(doc, 'The boats had names');
      expect(
        () => change('split', doc, boats, {'at': 0}),
        refuses('bad-request'),
      );
      expect(
        () => change('split', doc, boats, {'at': boats.para.text.length}),
        refuses('bad-request'),
      );
      // The last one of the book, and a heading in letters of another size.
      final last = find(doc, 'On market days');
      expect(
        () => change('join', doc, last, {'with': 'next'}),
        refuses('no-item'),
      );
      final heading = find(doc, 'The sound of it');
      expect(
        () => change('join', doc, heading, {'with': 'next'}),
        throwsA(
          isA<EngineError>().having(
            (e) => e.message,
            'message',
            'These two are set in different sizes, so they stay two.',
          ),
        ),
      );
      // A page that changed since it was read.
      final m = read(doc, boats.page);
      type(doc, boats, '${boats.para.text} So it says.');
      expect(
        () => change('split', doc, boats, {'at': 20, 'revision': m.revision}),
        refuses('stale'),
      );
      native.call('undo', {'doc': doc});
      expect(everything(doc), before);
      // A heading is what stands before the text under it, also when that was
      // changed since the file was opened.
      final book = open('journal.pdf');
      for (final again in [false, true]) {
        final thanks = find(book, 'I thank the people');
        expect(
          () => change('join', book, thanks, {'with': 'previous'}),
          refuses('locked'),
          reason: again ? 'changed' : 'as opened',
        );
        final longer = List.filled(5, 'And the dog, who had not asked.');
        type(book, thanks, '${thanks.para.text} ${longer.join(' ')}');
        native.call('undo', {'doc': book});
      }
      // The cells of a table stay cells.
      final table = open('writer.pdf');
      expect(
        () => change('join', table, find(table, '120'), {'with': 'next'}),
        refuses('locked'),
      );
      expect(steps(table), isEmpty);
    });
  });

  test('many small changes leave the spaces in a line as good as one does', () {
    // How wide each is in the lines of a paragraph that are set to both edges,
    // in ems; a space of this font is a third of one.
    List<List<double>> spaces(int doc, PagePara para) => [
      for (final line in linesOf(doc, para))
        if (line.full)
          [
            for (var i = 1; i < line.text.length - 1; i++)
              if (line.text[i] == ' ')
                (line.carets[i + 1] - line.carets[i]) / line.size,
          ],
    ];
    void expectEven(int doc, PagePara para, String reason) {
      for (final line in spaces(doc, para)) {
        final least = line.reduce(min), most = line.reduce(max);
        expect(least, greaterThan(0.199), reason: reason);
        expect(most, lessThan(0.701), reason: reason);
        expect(most - least, lessThan(0.005), reason: reason);
      }
    }

    final doc = open('pages.pdf');
    for (final start in ['The boats had names', 'The river is not a large']) {
      final were = find(doc, start).para;
      expectEven(doc, were, start);
      // A letter more in its first lines, again and again, then each of them
      // away again: every time a change by itself.
      for (final more in [true, false]) {
        for (var n = 0; n < 14; n++) {
          final at = find(doc, start);
          final text = at.para.text;
          final k = text.indexOf(' ', start.length + 3 * n);
          final want = more
              ? text.replaceRange(k, k, ' I')
              : text.replaceFirst(' I ', ' ');
          expect(type(doc, at, want)['changed'], isTrue);
          final now = find(doc, start).para;
          expect(now.text, want);
          expectEven(doc, now, '$start: $more $n');
        }
      }
      expect(find(doc, start).para.text, were.text);
    }
  });

  test('the items of a list are paragraphs of their own', () {
    final doc = open('writer.pdf');
    final m = read(doc, 0);
    final first = find(doc, 'Order the second workstation');
    double top(PageModel pm, String start) =>
        pm.lines.firstWhere((l) => l.text.startsWith(start)).quad.bounds.top;
    final want =
        '${first.para.text} The one in use now stays where it is, by the '
        'window, and goes on as before.';
    final r = type(doc, first, want);
    expect(PagePara.fromJson(r['para'] as Json).lines.length, 2);
    final now = read(doc, 0);
    // It wraps within itself; the items after it move down with their
    // numbers.
    final down = top(now, 'Train one more') - top(m, 'Train one more');
    expect(down, greaterThan(10));
    for (final start in ['2.', '3.', 'Review the naming']) {
      expect(top(now, start) - top(m, start), closeTo(down, 0.1));
    }
    expect(top(now, '1.'), closeTo(top(m, '1.'), 0.01));
    expect(
      find(doc, 'Train one more').para.text,
      'Train one more member of staff on the scanner.',
    );
  });

  test('in a list with its first lines set out, each entry is one', () {
    const entries = [
      [
        'A. Brandt and C. Curie. On the flow of water through old mills,',
        'together with notes about the wheel and the sound of it. 1931.',
      ],
      [
        'E. Fermi and B. Gauss. A study of level wells near the coast, in',
        'letters to the miller, who had not asked for them and did not',
        'answer, as far as anybody who was at the mill knows. 1948.',
      ],
      // No initial, after a last line that is full.
      [
        'Bertha Kepler. An account of the grain in wet years, and of men',
        'who measured it. 1950.',
      ],
      [
        'H. Mach and J. Noether. Some remarks upon measures of flour',
        'throughout the old mills, with a table of weights that nobody has',
        'used since. 1952.',
      ],
      ['M. Ohm. What the river says. 1960.'],
      // By chance the second line has its middle under that of the first.
      [
        'R. Stokes and A. Volta. The dog of the mill and other visitors, by',
        'two who came to see it and stayed until the lamps were out.',
        '1961.',
      ],
    ];
    for (final numbers in [false, true]) {
      final want = <String>[], lines = <(int, int, String)>[];
      for (final (i, entry) in entries.indexed) {
        final first = numbers ? '[${i + 1}] ${entry.first}' : entry.first;
        for (final (k, line) in [first, ...entry.skip(1)].indexed) {
          lines.add((k == 0 ? 50 : 64, 340 - 12 * lines.length, line));
        }
        want.add([first, ...entry.skip(1)].join(' '));
      }
      final path = p.join(tmp.path, 'entries-$numbers.pdf');
      writePage(path, lines);
      expect([
        for (final para in read(openFile(path), 0).paras) para.text,
      ], want);
    }
  });

  test('indices and exponents stay with their letters, whatever is done', () {
    // Several in a line, some with only a thin letter between them.
    const lines = [
      'In the book of the mill stand C_2H_4 and CO_2, H_2O and SO_4, with',
      'x^2y^2 and f_ig_j beside them, and under them t^2, l_i and l_j, which',
      'nobody there could read. The daughter of the miller said that x^2',
      'was the wheel and y^2 the water, and that z_i^2 was a guess.',
    ];
    final path = p.join(tmp.path, 'signs.pdf');
    writePage(path, [
      for (final (i, line) in lines.indexed) (50, 340 - 14 * i, line),
    ]);
    final doc = openFile(path);
    final want = lines.join(' ').replaceAll(RegExp('[_^]'), '');
    expect(paragraphs(doc), [want]);

    final at = find(doc, 'In the book');
    final box = at.para.parts.single.box;
    for (final (left, right) in [(0.0, -90.0), (0.0, 30.0), (40.0, -60.0)]) {
      final r = change('shape', doc, at, {
        'left': box.left + left,
        'right': box.right + right,
      });
      expect(r.para.text, want);
      expect(paragraphs(doc), [want]);
      // Typed into, it is set again within its new width.
      final first = find(doc, 'In the book');
      type(doc, first, want.replaceFirst('C2H4', 'the gases C2H4'));
      expect(paragraphs(doc), [want.replaceFirst('C2H4', 'the gases C2H4')]);
      native
        ..call('undo', {'doc': doc})
        ..call('undo', {'doc': doc});
    }

    final half = want.indexOf('The daughter');
    final parted = change('split', doc, at, {'at': half});
    expect(parted.para.text, want.substring(half));
    expect(paragraphs(doc), [
      want.substring(0, half).trimRight(),
      want.substring(half),
    ]);
    final joined = change('join', doc, find(doc, 'In the book'), {
      'with': 'next',
    });
    expect(joined.para.text, want);
    expect(paragraphs(doc), [want]);
  });

  test('typed up to the text beside it, a text stays by itself', () {
    final path = p.join(tmp.path, 'beside.pdf');
    writePage(path, [
      (50, 320, 'Chapter One'),
      (200, 320, 'The Mill'),
      (50, 290, 'Some words that stand under it, in a line of their own.'),
    ]);
    final doc = openFile(path);
    final head = find(doc, 'Chapter One');
    final beside = linesOf(doc, find(doc, 'The Mill').para).first.quad.bounds;
    const more = ' and the long way home to the river';
    var close = 0;
    for (var k = 2; k <= more.length; k++) {
      final want = 'Chapter One${more.substring(0, k)}'.trimRight();
      final para = PagePara.fromJson(type(doc, head, want)['para'] as Json);
      expect(para.text, want);
      final end = linesOf(doc, para).first.quad.bounds.right;
      if ((end - beside.left).abs() < 10) close++;
      expect(paragraphs(doc), [
        want,
        'Some words that stand under it, in a line of their own.',
        'The Mill',
      ]);
      native.call('undo', {'doc': doc});
    }
    // So near that a page would show one line of the two.
    expect(close, greaterThan(2));
  });

  test('typed into, a piece of a formula is found again', () {
    final doc = open('latex.pdf');
    for (final (was, want) in [
      ('n', 'b n'),
      ('σi2', 'σi2 and so it was that'),
      ('di − Fi(m)\uFFFD2', 'b di − Fi(m)\uFFFD2 and so it was that'),
    ]) {
      final line = read(doc, 0).lines.firstWhere((l) => l.text == was).line;
      final at = (page: 0, line: line, para: whole(doc, 0, line));
      final para = PagePara.fromJson(type(doc, at, want)['para'] as Json);
      expect(para.text, want);
      // Each line it is said to have shows what it is said to show.
      for (final (slot, line) in linesOf(doc, para).indexed) {
        final from = para.at[slot];
        expect(
          line.text.trim(),
          want.substring(from, from + para.len[slot]).trim(),
        );
      }
      native.call('undo', {'doc': doc});
    }
  });

  test('a word after a note\'s mark is set like the text, not the mark', () {
    final doc = open('latex.pdf');
    final noted = find(doc, 'A footnote keeps');
    expect(noted.para.text, endsWith('honest.1'));
    double right() => linesOf(doc, noted.para).first.quad.bounds.right;
    final before = right();
    final r = type(doc, noted, '${noted.para.text} and so');
    // In the text's own font, which has these letters; the mark's has not.
    expect(r['font'], isNull);
    expect(right() - before, greaterThan(30));
  });

  test('Chinese after a formula\'s letter is set like the Chinese', () {
    final doc = open('xelatex-cjk.pdf');
    for (final (start, letters) in [('其中 F', 'σi'), ('采样器', 'N = 2000')]) {
      final found = find(doc, start), text = found.para.text;
      final at = text.indexOf(letters) + letters.length;
      final r = type(doc, found, text.replaceRange(at, at, '的'));
      // In the font of the text, which has it; the formula's has not.
      expect(r['font'], isNull);
      final para = PagePara.fromJson(r['para'] as Json);
      final (slot, index) = para.placeOf(at);
      final line = linesOf(doc, para)[slot];
      expect(line.text[index], '的');
      // As wide as the text is high: not as small as an index.
      final wide = line.caret(index + 1).$1 - line.caret(index).$1;
      expect(wide, closeTo(10.9, 0.2));
      native.call('undo', {'doc': doc});
    }
  });
}
