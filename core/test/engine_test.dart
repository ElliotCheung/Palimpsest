// The engine on the files in testdata/, through the same binding the app
// uses. Needs palimpsest_native built (tool/build_native.ps1 on Windows;
// PALIMPSEST_NATIVE names it elsewhere).
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

String data(String name) {
  var dir = Directory.current.path;
  for (var i = 0; i < 4; i++) {
    final file = p.join(dir, 'testdata', name);
    if (File(file).existsSync()) return file;
    dir = p.dirname(dir);
  }
  throw StateError('testdata/$name not found');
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

  DocInfo open(String name, {String? password}) {
    final info = DocInfo.fromJson(
      native.call('open', {'path': data(name), 'password': ?password}),
    );
    opened.add(info.doc);
    return info;
  }

  PageModel model(int doc, int page) =>
      PageModel.fromJson(native.call('model', {'doc': doc, 'page': page}));

  String pageText(int doc, int page) =>
      native.call('text', {'doc': doc, 'page': page})['text'] as String;

  Matcher refuses(String code) =>
      throwsA(isA<EngineError>().having((e) => e.code, 'code', code));

  test('says which engine it is', () {
    expect(native.call('version')['mupdf'], startsWith('1.'));
  });

  test('opens a LaTeX file and lists its lines', () {
    final info = open('latex.pdf');
    expect(info.locked, isFalse);
    expect(info.pages, 1);
    expect(info.producer, contains('pdfTeX'));
    final m = model(info.doc, 0);
    expect(m.lines, isNotEmpty);
    expect(m.lines.first.text, 'Bayesian inversion of resistivity logs');
    expect(m.lines.where((l) => l.editable), isNotEmpty);
    expect(m.blocks, isNotEmpty);
  });

  test('refuses what is not a PDF', () {
    expect(
      () => native.call('open', {'path': data('red.png')}),
      refuses('not-pdf'),
    );
  });

  test('draws a page', () {
    final info = open('book.pdf');
    final pixels = native.render(doc: info.doc, page: 0, scale: 0.5)!;
    expect(pixels.width, (info.sizes[0].$1 * 0.5).round());
    expect(pixels.rgba.length, pixels.width * pixels.height * 4);
    // Paper is white, and something is printed on it.
    expect(pixels.rgba.take(4), [255, 255, 255, 255]);
    expect(pixels.rgba.any((b) => b < 100), isTrue);
    final part = native.render(
      doc: info.doc,
      page: 0,
      scale: 2,
      clip: [72, 50, 172, 100],
    )!;
    expect(part.width, 200);
    expect(part.height, 100);
  });

  test('changes a word and keeps the rest of the page where it was', () {
    final info = open('latex.pdf');
    final before = model(info.doc, 0);
    final line = before.lines.firstWhere((l) => l.text.contains('driller'));
    final result = EditResult.fromJson(
      native.call('replace', {
        'doc': info.doc,
        'page': 0,
        'find': 'driller',
        'replace': 'geologist',
        'revision': before.revision,
      }),
    );
    expect(result.changed, isTrue);
    expect(result.text, contains('geologist'));
    final after = model(info.doc, 0);
    expect(after.revision, isNot(before.revision));
    expect(after.lines.length, before.lines.length);
    for (final l in after.lines) {
      final old = before.lines[l.line];
      if (l.line == line.line) continue;
      expect(l.text, old.text);
      for (var i = 0; i < 8; i++) {
        expect(l.quad.points[i], closeTo(old.quad.points[i], 0.05));
      }
    }
    // A line of a justified paragraph keeps its right edge.
    if (line.full) {
      expect(result.edge, 'kept');
      expect(
        after.lines[line.line].quad.bounds.right,
        closeTo(line.quad.bounds.right, 0.3),
      );
    }
    expect(pageText(info.doc, 0), contains('geologist'));
  });

  test('a change sent for an old reading of the page is refused', () {
    final info = open('writer.pdf');
    final m = model(info.doc, 0);
    native.call('replace', {
      'doc': info.doc,
      'page': 0,
      'find': 'second quarter',
      'replace': 'third quarter',
    });
    expect(
      () => native.call('editLine', {
        'doc': info.doc,
        'page': 0,
        'line': 0,
        'text': 'x',
        'revision': m.revision,
      }),
      refuses('stale'),
    );
  });

  test('says when the words are not there, or are there twice', () {
    final info = open('writer.pdf');
    expect(
      () => native.call('replace', {
        'doc': info.doc,
        'page': 0,
        'find': 'no such words here',
        'replace': 'x',
      }),
      refuses('not-found'),
    );
    final m = model(info.doc, 0);
    final twice = m.lines.firstWhere(
      (l) => ' the '.allMatches(l.text).length > 1,
    );
    expect(twice, isNotNull);
    expect(
      () => native.call('replace', {
        'doc': info.doc,
        'page': 0,
        'find': 'the',
        'replace': 'a',
      }),
      refuses('ambiguous'),
    );
  });

  test('undo and redo bring the page back exactly', () {
    final info = open('writer.pdf');
    final before = model(info.doc, 0);
    native.call('replace', {
      'doc': info.doc,
      'page': 0,
      'find': 'second quarter',
      'replace': 'third quarter',
    });
    expect(pageText(info.doc, 0), contains('third quarter'));
    var history = History.fromJson(native.call('undo', {'doc': info.doc}));
    expect(history.canRedo, isTrue);
    expect(history.changed, isFalse);
    final undone = model(info.doc, 0);
    expect(
      [for (final l in undone.lines) l.text],
      [for (final l in before.lines) l.text],
    );
    history = History.fromJson(native.call('redo', {'doc': info.doc}));
    expect(history.canUndo, isTrue);
    expect(pageText(info.doc, 0), contains('third quarter'));
  });

  test('new characters come from a font on this computer, and it says so', () {
    final info = open('latex.pdf');
    final m = model(info.doc, 0);
    final line = m.lines.firstWhere((l) => l.editable && l.text.length > 30);
    final result = EditResult.fromJson(
      native.call('editLine', {
        'doc': info.doc,
        'page': 0,
        'line': line.line,
        'text': '${line.text} Quiz & Köln',
      }),
    );
    expect(result.changed, isTrue);
    expect(pageText(info.doc, 0), contains('Quiz & Köln'));
    // The subset in the file has no Q, so a font had to be found for it.
    expect(result.font, isNotNull);
  });

  test('edits Chinese text', () {
    final info = open('xelatex-cjk.pdf');
    final m = model(info.doc, 0);
    final line = m.lines.firstWhere((l) => l.text.contains('有多远'));
    native.call('editLine', {
      'doc': info.doc,
      'page': 0,
      'line': line.line,
      'text': line.text.replaceFirst('有多远', '有多近'),
    });
    expect(pageText(info.doc, 0), contains('有多近'));
  });

  test('saves a copy that opens again with the change in it', () {
    final info = open('latex.pdf');
    native.call('replace', {
      'doc': info.doc,
      'page': 0,
      'find': 'driller',
      'replace': 'geologist',
    });
    final out = p.join(tmp.path, 'saved.pdf');
    final saved = native.call('save', {'doc': info.doc, 'path': out});
    expect(saved['changed'], isFalse);
    expect(File(out).lengthSync(), greaterThan(1000));
    final again = DocInfo.fromJson(native.call('open', {'path': out}));
    opened.add(again.doc);
    expect(pageText(again.doc, 0), contains('geologist'));
    // The file it came from is as it was.
    final original = open('latex.pdf');
    expect(pageText(original.doc, 0), contains('driller'));
  });

  group('protected files', () {
    test('a file with a password stays shut until it is given', () {
      final info = open('enc-user.pdf');
      expect(info.locked, isTrue);
      expect(
        () => native.call('model', {'doc': info.doc, 'page': 0}),
        refuses('locked'),
      );
      expect(native.render(doc: info.doc, page: 0), isNull);
      expect(
        () => native.call('unlock', {'doc': info.doc, 'password': 'nope'}),
        refuses('wrong-password'),
      );
      final unlocked = DocInfo.fromJson(
        native.call('unlock', {'doc': info.doc, 'password': 'open sesame'}),
      );
      expect(unlocked.locked, isFalse);
      expect(unlocked.encrypted, isTrue);
      expect(unlocked.pages, greaterThan(0));
      expect(model(info.doc, 0).lines, isNotEmpty);
    });

    test('a file that only restricts changes opens without asking', () {
      final info = open('enc-owner.pdf');
      expect(info.locked, isFalse);
      expect(info.encrypted, isTrue);
      expect(info.restricted, isTrue);
      expect(info.mayChange, isFalse);
      final m = model(info.doc, 0);
      expect(m.lines, isNotEmpty);
      // Its owner did not allow changes: none is made without their word.
      final line = m.lines.firstWhere((l) => l.editable);
      Json change() => native.call('editLine', {
        'doc': info.doc,
        'page': 0,
        'line': line.line,
        'text': '${line.text} x',
      });
      expect(change, refuses('restricted'));
      expect(
        () => native.call('save', {
          'doc': info.doc,
          'path': p.join(tmp.path, 'stripped.pdf'),
          'protect': 'none',
        }),
        refuses('restricted'),
      );
      final owner = DocInfo.fromJson(
        native.call('unlock', {'doc': info.doc, 'password': 'boss'}),
      );
      expect(owner.restricted, isFalse);
      expect(owner.mayChange, isTrue);
      expect(change()['changed'], isTrue);
    });

    test('an older RC4 file opens with its password', () {
      final info = open('enc-rc4.pdf', password: 'old');
      expect(info.locked, isFalse);
      expect(info.pages, greaterThan(0));
    });

    test('saving keeps, removes or sets the password', () {
      final info = open('enc-user.pdf', password: 'boss');
      final m = model(info.doc, 0);
      final line = m.lines.firstWhere((l) => l.editable);
      native.call('editLine', {
        'doc': info.doc,
        'page': 0,
        'line': line.line,
        'text': '${line.text} x',
      });
      final kept = p.join(tmp.path, 'kept.pdf');
      native.call('save', {'doc': info.doc, 'path': kept});
      final a = DocInfo.fromJson(native.call('open', {'path': kept}));
      opened.add(a.doc);
      expect(a.locked, isTrue);

      final plain = p.join(tmp.path, 'plain.pdf');
      native.call('save', {'doc': info.doc, 'path': plain, 'protect': 'none'});
      final b = DocInfo.fromJson(native.call('open', {'path': plain}));
      opened.add(b.doc);
      expect(b.locked, isFalse);
      expect(b.encrypted, isFalse);

      final fresh = p.join(tmp.path, 'fresh.pdf');
      native.call('save', {
        'doc': info.doc,
        'path': fresh,
        'protect': 'password',
        'userPassword': 'new words',
      });
      final c = DocInfo.fromJson(native.call('open', {'path': fresh}));
      opened.add(c.doc);
      expect(c.locked, isTrue);
      expect(
        DocInfo.fromJson(
          native.call('unlock', {'doc': c.doc, 'password': 'new words'}),
        ).locked,
        isFalse,
      );
    });
  });

  test('fills in a form', () {
    final info = open('form.pdf');
    expect(info.fields, greaterThan(0));
    List<PdfField> fields() => [
      for (final w
          in native.call('widgets', {'doc': info.doc, 'page': 0})['widgets']
              as List)
        PdfField.fromJson(w as Json),
    ];
    final before = fields();
    final name = before.firstWhere((f) => f.type == 'text');
    final box = before.firstWhere((f) => f.type == 'checkbox');
    final city = before.firstWhere((f) => f.type == 'combo');
    expect(name.fillable, isTrue);
    native.call('field', {
      'doc': info.doc,
      'page': 0,
      'widget': name.widget,
      'value': 'Ada 张',
    });
    native.call('field', {
      'doc': info.doc,
      'page': 0,
      'widget': box.widget,
      'on': true,
    });
    native.call('field', {
      'doc': info.doc,
      'page': 0,
      'widget': city.widget,
      'value': city.options.last,
    });
    final after = fields();
    expect(after[name.widget].value, 'Ada 张');
    expect(after[box.widget].on, isTrue);
    expect(after[city.widget].value, city.options.last);
    native.call('undo', {'doc': info.doc});
    expect(fields()[city.widget].value, '');
  });

  test('reads the contents, links and searches', () {
    final info = open('book.pdf');
    final outline = [
      for (final o
          in native.call('outline', {'doc': info.doc})['outline'] as List)
        OutlineItem.fromJson(o as Json),
    ];
    expect(outline.map((o) => o.title), contains('Chapter 2'));
    expect(outline[1].children.single.page, 1);
    final links = [
      for (final l
          in native.call('links', {'doc': info.doc, 'page': 0})['links']
              as List)
        PageLink.fromJson(l as Json),
    ];
    expect(links.any((l) => l.page == 2), isTrue);
    expect(links.any((l) => l.uri != null), isTrue);
    final hits = [
      for (final h
          in native.call('search', {
                'doc': info.doc,
                'query': 'chapter',
              })['hits']
              as List)
        SearchHit.fromJson(h as Json),
    ];
    expect(hits.map((h) => h.page).toSet(), {0, 1, 2});
    final selected = native.call('select', {
      'doc': info.doc,
      'page': 0,
      'a': [70, 70],
      'b': [300, 120],
    });
    expect(selected['text'], contains('quick brown fox'));
  });

  test('moves, replaces and removes a picture', () {
    final info = open('book.pdf');
    var m = model(info.doc, 0);
    final picture = m.drawings.firstWhere((d) => d.isImage);
    final was = picture.quad.bounds;
    native.call('move', {
      'doc': info.doc,
      'page': 0,
      'drawings': [picture.drawing],
      'dx': 30,
      'dy': 40,
    });
    m = model(info.doc, 0);
    final now = m.drawings[picture.drawing].quad.bounds;
    expect(now.left, closeTo(was.left + 30, 0.1));
    expect(now.top, closeTo(was.top + 40, 0.1));
    native.call('replaceImage', {
      'doc': info.doc,
      'page': 0,
      'drawing': picture.drawing,
      'path': data('blue.png'),
    });
    m = model(info.doc, 0);
    expect(m.drawings.where((d) => d.isImage), isNotEmpty);
    native.call('remove', {
      'doc': info.doc,
      'page': 0,
      'drawings': [picture.drawing],
    });
    expect(model(info.doc, 0).drawings.length, m.drawings.length - 1);
    final history = History.fromJson(native.call('history', {'doc': info.doc}));
    expect(history.steps.length, 3);
  });

  group('typing into a paragraph', () {
    PageModel read(int doc) => PageModel.fromJson(
      native.call('model', {'doc': doc, 'page': 0, 'carets': true}),
    );
    PagePara paraWith(PageModel m, String words) =>
        m.paras.firstWhere((p) => p.text.contains(words));
    Json type(int doc, PagePara para, String text) => native.call('type', {
      'doc': doc,
      'page': 0,
      'line': para.lines.first,
      'text': text,
    });

    test('a paragraph reads as one text, a broken word joined', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = paraWith(m, 'Logging-while-drilling');
      expect(para.lines.length, 5);
      expect(para.wraps, isTrue);
      // "for-" at the end of a line and "mation" on the next are one word.
      expect(para.text, contains('response of the formation around'));
      // Each line shows its share of the text.
      for (final (k, li) in para.lines.indexed) {
        final shown = para.text.substring(para.at[k], para.at[k] + para.len[k]);
        expect(m.lines[li].text, startsWith(shown));
        expect(m.lines[li].carets.length, m.lines[li].text.length + 1);
      }
      // A table row stands alone.
      final row = m.lines.firstWhere((l) => l.text.startsWith('Sand'));
      expect(m.paraOf(row)!.lines, [row.line]);
      expect(m.paraOf(row)!.wraps, isFalse);
    });

    test('a few words more stay in the paragraph\'s lines', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = paraWith(m, 'Logging-while-drilling');
      final want = para.text.replaceFirst(
        'around the borehole',
        'around the deep borehole',
      );
      final r = type(info.doc, para, want);
      expect(r['changed'], isTrue);
      expect(r['grew'], isNull);
      final after = read(info.doc);
      final now = PagePara.fromJson(r['para'] as Json);
      expect(now.text, want);
      expect(now.lines.length, 5);
      // The first line was not touched; the others end at the margin still.
      expect(after.lines[now.lines[0]].text, m.lines[para.lines[0]].text);
      final right = m.lines[para.lines[1]].quad.bounds.right;
      for (final li in now.lines.take(4)) {
        expect(after.lines[li].quad.bounds.right, closeTo(right, 0.5));
      }
      // Nothing else on the page moved.
      expect(
        [for (final l in after.lines) l.quad.bounds.top],
        [for (final l in m.lines) l.quad.bounds.top],
      );
      native.call('undo', {'doc': info.doc});
      expect(
        [for (final l in read(info.doc).lines) l.text],
        [for (final l in m.lines) l.text],
      );
    });

    test('a sentence more adds a line and moves what is under it', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = paraWith(m, 'Logging-while-drilling');
      final want = para.text.replaceFirst(
        'around the borehole',
        'around the borehole, in the reservoir section and above it, all '
            'along the borehole',
      );
      final r = type(info.doc, para, want);
      expect(r['grew'], 1);
      expect(r['touches'], isNull);
      final after = read(info.doc);
      final now = PagePara.fromJson(r['para'] as Json);
      expect(now.lines.length, 6);
      expect(now.text, want);
      final words = [
        for (final (k, li) in now.lines.indexed)
          after.lines[li].text.substring(0, now.len[k]),
      ].join(' ');
      expect(words.replaceAll(' ', ''), want.replaceAll(' ', ''));
      double top(PageModel pm, String start) =>
          pm.lines.firstWhere((l) => l.text.startsWith(start)).quad.bounds.top;
      final pitch =
          m.lines[para.lines[1]].quad.bounds.top -
          m.lines[para.lines[0]].quad.bounds.top;
      // The next paragraph goes down a line; further down the white between
      // things takes it up, and the figure's caption stays.
      expect(
        top(after, 'The sampler'),
        closeTo(top(m, 'The sampler') + pitch, 0.2),
      );
      expect(top(after, 'Figure 1'), closeTo(top(m, 'Figure 1'), 0.01));
      native.call('undo', {'doc': info.doc});
      expect(
        [for (final l in read(info.doc).lines) l.quad.bounds.top],
        [for (final l in m.lines) l.quad.bounds.top],
      );
    });

    test('a sentence less takes a line away and brings the rest up', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = paraWith(m, 'Logging-while-drilling');
      final from = para.text.indexOf('The inversion'),
          to = para.text.indexOf('In this section');
      final want = para.text.substring(0, from) + para.text.substring(to);
      final r = type(info.doc, para, want);
      final after = read(info.doc);
      final now = PagePara.fromJson(r['para'] as Json);
      expect(now.text, want);
      expect(now.lines.length, lessThan(5));
      final gone = 5 - now.lines.length;
      double top(PageModel pm) => pm.lines
          .firstWhere((l) => l.text.startsWith('The sampler'))
          .quad
          .bounds
          .top;
      final pitch =
          m.lines[para.lines[1]].quad.bounds.top -
          m.lines[para.lines[0]].quad.bounds.top;
      expect(top(after), closeTo(top(m) - gone * pitch, 0.2));
    });

    test('Chinese text wraps between any two characters', () {
      final info = open('xelatex-cjk.pdf');
      final m = read(info.doc);
      final para = m.paras.firstWhere((p) => p.lines.length > 1 && p.wraps);
      final at = para.text.length ~/ 3;
      final want = '${para.text.substring(0, at)}测量${para.text.substring(at)}';
      final r = type(info.doc, para, want);
      expect(r['changed'], isTrue);
      final after = read(info.doc);
      final now = PagePara.fromJson(r['para'] as Json);
      expect(now.text, want);
      final words = [
        for (final (k, li) in now.lines.indexed)
          after.lines[li].text.substring(0, now.len[k]),
      ].join();
      expect(words.replaceAll(' ', ''), want.replaceAll(' ', ''));
    });

    test('a line that stands alone grows at its end', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final row = m.lines.firstWhere((l) => l.text.startsWith('Sand'));
      final para = m.paraOf(row)!;
      final r = type(
        info.doc,
        para,
        para.text.replaceFirst('Sand', 'Sandstone'),
      );
      expect(r['changed'], isTrue);
      final after = read(info.doc);
      expect(after.lines[row.line].text, startsWith('Sandstone'));
      expect(after.lines.length, m.lines.length);
    });
  });
}
