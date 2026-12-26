// The engine on the files in testdata/, through the same binding the app
// uses. Needs palimpsest_native built (tool/build_native.ps1 on Windows;
// PALIMPSEST_NATIVE names it elsewhere).
import 'dart:io';
import 'dart:typed_data';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  closeOpened();
  removeFolder();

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

  test('a letter the font lacks comes from one as slanted and as heavy', () {
    for (final (font, heavy) in [
      ('Courier-Oblique', false),
      ('Courier-BoldOblique', true),
      ('Helvetica-Oblique', false),
      ('Helvetica-BoldOblique', true),
      ('Times-BoldItalic', true),
    ]) {
      final path = p.join(tmp.path, '$font.pdf');
      writePage(path, [(50, 300, 'The angle is small here')], font: font);
      final info = open(path);
      final r = native.call('replace', {
        'doc': info.doc,
        'page': 0,
        'find': 'angle',
        'replace': 'angle ω',
      });
      final used = '${(r['font'] as Json)['name']}';
      printOnFailure('$font: $used');
      expect(used, matches(RegExp('Italic|Oblique')));
      expect(used.contains('Bold'), heavy);
    }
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

  test('a picture is saved as the file holds it', () {
    final info = open('writer.pdf');
    final m = model(info.doc, 0);
    final picture = m.drawings.firstWhere((d) => d.isImage);
    // Asked without a place to write to: what it is, and nothing written.
    final facts = native.call('exportImage', {
      'doc': info.doc,
      'page': 0,
      'drawing': picture.drawing,
    });
    expect(facts['format'], 'png');
    expect((facts['width'], facts['height']), (picture.width, picture.height));
    expect(facts['written'], isFalse);
    // Its own pixels, not the size it has on the page.
    final png = p.join(tmp.path, 'picture.png');
    native.call('exportImage', {
      'doc': info.doc,
      'page': 0,
      'drawing': picture.drawing,
      'path': png,
    });
    final bytes = File(png).readAsBytesSync();
    expect(bytes.sublist(0, 8), [
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    ]);
    final header = ByteData.sublistView(bytes, 16, 24);
    expect(
      (header.getUint32(0), header.getUint32(4)),
      (picture.width, picture.height),
    );

    // A JPEG comes out byte for byte as it went in.
    final added = native.call('insertImage', {
      'doc': info.doc,
      'page': 0,
      'path': data('green.jpg'),
      'x': 320,
      'y': 540,
      'width': 60,
    });
    final jpg = p.join(tmp.path, 'picture.jpg');
    final saved = native.call('exportImage', {
      'doc': info.doc,
      'page': 0,
      'drawing': added['drawing'],
      'path': jpg,
    });
    expect(saved['format'], 'jpg');
    expect((saved['width'], saved['height']), (48, 32));
    expect(
      File(jpg).readAsBytesSync(),
      File(data('green.jpg')).readAsBytesSync(),
    );
    // Saving a picture changes nothing in the file: one step, the picture
    // that was added.
    final history = History.fromJson(native.call('history', {'doc': info.doc}));
    expect(history.steps.length, 1);
    expect(
      () => native.call('exportImage', {
        'doc': info.doc,
        'page': 0,
        'drawing': 99,
      }),
      refuses('no-item'),
    );

    // A file whose owner does not allow copying keeps its pictures too,
    // until the owner's password is given.
    final kept = open('enc-owner.pdf');
    expect(kept.mayCopy, isFalse);
    final theirs = model(kept.doc, 0).drawings.firstWhere((d) => d.isImage);
    Json take() => native.call('exportImage', {
      'doc': kept.doc,
      'page': 0,
      'drawing': theirs.drawing,
      'path': p.join(tmp.path, 'theirs.png'),
    });
    expect(take, refuses('restricted'));
    expect(File(p.join(tmp.path, 'theirs.png')).existsSync(), isFalse);
    native.call('unlock', {'doc': kept.doc, 'password': 'boss'});
    expect(take()['written'], isTrue);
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

  group('formulas, columns and widths', () {
    PageModel read(int doc, {int page = 0}) => PageModel.fromJson(
      native.call('model', {'doc': doc, 'page': page, 'carets': true}),
    );
    Json type(int doc, PagePara para, String text, {int page = 0}) =>
        native.call('type', {
          'doc': doc,
          'page': page,
          'line': para.lines.first,
          'text': text,
        });

    test('an index belongs to the line it is set in', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      // "σ" with its small "i" below the line is one line of text, not two.
      final line = m.lines.singleWhere(
        (l) => l.text.contains('declared noise'),
      );
      expect(line.text, startsWith('where F is the forward operator and σi'));
      expect(line.editable, isTrue);
    });

    test('a paragraph with a formula in it is set again whole', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      // "N = 2000" is set in the formula fonts, in the middle of the words.
      final para = m.paras.firstWhere((p) => p.text.contains('The sampler'));
      expect(para.lines.length, 2);
      expect(para.wraps, isTrue);
      expect(para.text, contains('N = 2000'));
      final want = para.text.replaceFirst(
        'Each model',
        'Each model, drawn after a warm-up of five hundred steps that are '
            'thrown away before anything is counted or kept for the figures,',
      );
      expect(type(info.doc, para, want)['changed'], isTrue);
      final after = read(info.doc);
      final now = after.paras.firstWhere((p) => p.text.contains('The sampler'));
      expect(now.lines.length, 3);
      expect(now.text.replaceAll(' ', ''), want.replaceAll(' ', ''));
      // The display formula under it was moved down, not broken up.
      expect(pageText(info.doc, 0), contains('(1)'));
      expect(after.lines.length, m.lines.length + 1);
      native.call('undo', {'doc': info.doc});
      final back = read(info.doc);
      expect(
        [for (final l in back.lines) l.text],
        [for (final l in m.lines) l.text],
      );
    });

    test('two columns are read apart, and what does not fit goes on in the '
        'next', () {
      final info = open('two-columns.pdf');
      final m = read(info.doc);
      final (width, _) = info.sizes[0];
      // No line runs across the white between the columns.
      for (final l in m.lines) {
        final box = l.quad.bounds;
        expect(
          box.left > width / 2 || box.right < width / 2 + 8,
          isTrue,
          reason: l.text,
        );
      }
      bool left(PageLine l) => l.quad.bounds.right < width / 2 + 8;
      final para = m.paras.firstWhere(
        (p) => p.wraps && p.lines.length >= 4 && left(m.lines[p.lines.first]),
      );
      // The last lines of the left column, whose paragraph goes on in the
      // right one: as low as its text goes.
      final over = m.paras.firstWhere((p) => p.split > 0);
      final foot = m.lines[over.lines[over.split - 1]].quad.bounds.top;
      final cut = para.text.indexOf(' ', para.text.length ~/ 2);
      final want =
          '${para.text.substring(0, cut)} and so the walls are read twice${para.text.substring(cut)}';
      expect(type(info.doc, para, want)['changed'], isTrue);
      final after = read(info.doc);
      expect(
        after.paras.any(
          (p) => p.text.replaceAll(' ', '') == want.replaceAll(' ', ''),
        ),
        isTrue,
      );
      // The left column is no longer than it was: the line it has too many
      // stands at the head of the right one, with the rest of its paragraph.
      final now = after.paras.firstWhere((p) => p.split > 0);
      expect(now.text, over.text);
      expect(now.split, over.split - 1);
      expect(
        after.lines[now.lines[now.split - 1]].quad.bounds.top,
        closeTo(foot, 0.1),
      );
      final head = after.lines[now.lines[now.split]];
      expect(left(head), isFalse);
      expect(
        head.quad.bounds.top,
        closeTo(m.lines[over.lines[over.split]].quad.bounds.top, 0.1),
      );
      expect(
        head.text,
        m.lines[over.lines[over.split - 1]].text,
        reason: 'the very line that had no room',
      );
      // Every other paragraph reads as it did.
      List<String> texts(PageModel pm, PagePara but) => [
        for (final p in pm.paras)
          if (p != but) p.text,
      ]..sort();
      expect(
        texts(
          after,
          after.paras.firstWhere((p) => p.text.contains('are read twice')),
        ),
        texts(m, para),
      );
    });

    test('a squeezed line reads with its spaces and ends at the margin', () {
      // Its letter spacing is as wide as a space, and a kern takes it back
      // after every letter but the last of a word.
      final info = open('journal.pdf');
      final m = read(info.doc);
      final line = m.lines.firstWhere((l) => l.text.contains('wheel'));
      expect(
        line.text,
        'those years, and the wheel turned faster on the days after',
      );
      expect(line.quad.bounds.right, closeTo(285, 0.3));
      // And it is one of its paragraph's lines, which is typed in as any.
      final para = m.paraOf(line)!;
      expect(para.lines.length, greaterThan(5));
      final want = para.text.replaceFirst(
        'turned faster',
        'turned much faster',
      );
      expect(type(info.doc, para, want)['changed'], isTrue);
      final after = read(info.doc);
      expect(after.paras.any((p) => p.text == want), isTrue);
      for (final l in after.lines) {
        if (l.quad.bounds.left < 290 && l.size == 10) {
          expect(l.quad.bounds.right, lessThan(285.6), reason: l.text);
        }
      }
    });

    test('a running head over a column does not widen the column', () {
      final info = open('journal.pdf');
      final m = read(info.doc);
      final head = m.lines.firstWhere(
        (l) => l.text.contains('Mill Society (2026)'),
      );
      expect(head.quad.bounds.width, greaterThan(480));
      final first = m.paras.firstWhere((p) => p.text.startsWith('The river'));
      expect(first.lines.length, 5);
      expect(first.text, endsWith('by a clerk with time to spare.'));
      expect(first.lines, isNot(contains(head.line)));
    });

    test('a paragraph cut by the foot of a column goes on in the next', () {
      final info = open('journal.pdf');
      final m = read(info.doc);
      final para = m.paras.firstWhere(
        (p) => p.text.startsWith('What the clerk'),
      );
      expect(para.split, 7);
      expect(para.lines.length, 10);
      // Each column's part is picked alone when it is moved.
      expect(para.partOf(para.lines.first), para.lines.sublist(0, 7));
      expect(para.partOf(para.lines.last), para.lines.sublist(7));
      expect(para.text, contains('so that a reader who doubts the clerk'));
      expect(para.text, endsWith('in the end.'));
      final foot = m.lines[para.lines[para.split - 1]].quad.bounds;
      final headOfNext = m.lines[para.lines[para.split]].quad.bounds;
      expect(foot.right, closeTo(285, 0.3));
      expect(headOfNext.left, closeTo(310, 0.3));
      expect(headOfNext.top, lessThan(foot.top));
      // The one after it in the right column is its own.
      final next = m.paras.firstWhere(
        (p) => p.text.startsWith('The green book'),
      );
      expect(next.split, 0);
      final nextTop = m.lines[next.lines.first].quad.bounds.top;

      // Words added in the left column push others over into the right one,
      // and what stands under the paragraph there moves down.
      const more =
          ' The clerk wrote to the miller, who did not answer for a month.';
      final cut = para.text.indexOf(' The level');
      final want =
          para.text.substring(0, cut) + more + para.text.substring(cut);
      final r = type(info.doc, para, want);
      expect(r['changed'], isTrue);
      expect(r['grew'], 1);
      final after = read(info.doc);
      final now = after.paras.firstWhere(
        (p) => p.text.startsWith('What the clerk'),
      );
      expect(now.text, want);
      expect(now.split, 7);
      expect(now.lines.length, 11);
      for (final (k, li) in now.lines.indexed) {
        final box = after.lines[li].quad.bounds;
        if (k < now.split) {
          expect(box.right, lessThan(285.6), reason: after.lines[li].text);
        } else {
          expect(box.left, closeTo(310, 0.3), reason: after.lines[li].text);
          expect(box.right, lessThan(545.6), reason: after.lines[li].text);
        }
      }
      // The left column is still full to its foot.
      expect(
        after.lines[now.lines[now.split - 1]].quad.bounds.top,
        closeTo(foot.top, 0.1),
      );
      final moved = after.paras.firstWhere(
        (p) => p.text.startsWith('The green book'),
      );
      expect(
        after.lines[moved.lines.first].quad.bounds.top,
        closeTo(nextTop + 12, 0.1),
      );
      // The first paragraph, the head and the small print stand as they stood.
      for (final text in [
        'The river that runs past the mill was measured',
        '12',
      ]) {
        final was = m.lines.firstWhere((l) => l.text == text).quad.bounds;
        final isNow = after.lines.firstWhere((l) => l.text == text).quad.bounds;
        expect(isNow.top, closeTo(was.top, 0.01));
      }

      // Taken out again, the words come back and the column closes up.
      expect(type(info.doc, now, para.text)['changed'], isTrue);
      final back = read(info.doc);
      final again = back.paras.firstWhere(
        (p) => p.text.startsWith('What the clerk'),
      );
      expect(again.text, para.text);
      expect(again.lines.length, 10);
      final closed = back.paras.firstWhere(
        (p) => p.text.startsWith('The green book'),
      );
      expect(
        back.lines[closed.lines.first].quad.bounds.top,
        closeTo(nextTop, 0.1),
      );
    });

    test('lines twice their size apart are one paragraph', () {
      final info = open('journal.pdf');
      final m = read(info.doc, page: 1);
      final para = m.paras.firstWhere(
        (p) => p.text.startsWith('I thank the people'),
      );
      expect(para.lines.length, 3);
      expect(para.text, endsWith('told me where to look.'));
      final second = m.paras.firstWhere(
        (p) => p.text.startsWith('The town hall'),
      );
      expect(second.lines.length, 3);
      final secondTop = m.lines[second.lines.first].quad.bounds.top;
      // The title over them and the empty line are no part of it.
      expect(m.paras.firstWhere((p) => p.text == 'Thanks').lines.length, 1);

      const more =
          ' The miller lent me his own chair, which I still have and mean to give back.';
      final want = para.text + more;
      final r = type(info.doc, para, want, page: 1);
      expect(r['changed'], isTrue);
      expect(r['grew'], 1);
      final after = read(info.doc, page: 1);
      final now = after.paras.firstWhere(
        (p) => p.text.startsWith('I thank the people'),
      );
      expect(now.text, want);
      expect(now.lines.length, 4);
      // The new line is as far under the last as the others are apart.
      final tops = [
        for (final li in now.lines) after.lines[li].quad.bounds.top,
      ];
      for (var i = 1; i < tops.length; i++) {
        expect(tops[i] - tops[i - 1], closeTo(24, 0.1));
      }
      final moved = after.paras.firstWhere(
        (p) => p.text.startsWith('The town hall'),
      );
      expect(
        after.lines[moved.lines.first].quad.bounds.top,
        closeTo(secondTop + 24, 0.1),
      );
      // The page's number stays at the foot.
      final folio = after.lines.firstWhere((l) => l.text == 'v').quad.bounds;
      expect(
        folio.top,
        closeTo(m.lines.firstWhere((l) => l.text == 'v').quad.bounds.top, 0.01),
      );
    });

    test(
      'a letter the file never measured is as wide as its font draws it',
      () {
        // The file lists widths only for the letters it used: x, q and k are
        // in its font, but not in its list.
        final info = open('widths.pdf');
        final m = read(info.doc);
        final para = m.paras.firstWhere(
          (p) => p.text.contains('depth of the bed'),
        );
        final want = para.text.replaceFirst('told with', 'told exactly with');
        final r = type(info.doc, para, want);
        expect(r['changed'], isTrue);
        // Set in the file's own font, which has the letters.
        expect(r['font'], isNull);
        final after = read(info.doc);
        final line = after.lines.firstWhere((l) => l.text.contains('exactly'));
        // Read back as one word: a letter given the wrong width leaves a gap
        // that reads as a space ("ex a c tly").
        expect(line.text, contains(' exactly with '));
        // And the same in the saved file, which carries the widths now.
        final copy = p.join(tmp.path, 'widths-typed.pdf');
        native.call('save', {'doc': info.doc, 'path': copy, 'copy': true});
        final again = DocInfo.fromJson(native.call('open', {'path': copy}));
        opened.add(again.doc);
        expect(pageText(again.doc, 0), contains('told exactly with'));
      },
    );

    test('undo still takes a change back after a copy was saved', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final line = m.lines.firstWhere((l) => l.text.contains('tools measure'));
      native.call('editLine', {
        'doc': info.doc,
        'page': 0,
        'line': line.line,
        'text': line.text.replaceFirst('tools', 'sondes'),
      });
      native.call('save', {
        'doc': info.doc,
        'path': p.join(tmp.path, 'copy-then-undo.pdf'),
        'copy': true,
      });
      expect(native.call('undo', {'doc': info.doc})['done'], isTrue);
      expect(read(info.doc).lines[line.line].text, line.text);
      expect(native.call('history', {'doc': info.doc})['steps'], ['Edit text']);
    });
  });

  group('fonts, new text and pictures', () {
    PageModel read(int doc) => PageModel.fromJson(
      native.call('model', {'doc': doc, 'page': 0, 'carets': true}),
    );

    test('a paragraph is set in another size, and undone', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = m.paras.firstWhere((p) => p.text.contains('Logging-while'));
      final r = native.call('style', {
        'doc': info.doc,
        'page': 0,
        'line': para.lines.first,
        'size': 9,
      });
      expect(r['changed'], isTrue);
      final after = read(info.doc);
      final now = after.paras.firstWhere(
        (p) => p.text.contains('Logging-while'),
      );
      // The same words, smaller, in fewer lines; what was under it came up.
      expect(now.text.replaceAll(' ', ''), para.text.replaceAll(' ', ''));
      expect(after.lines[now.lines.first].size, closeTo(9, 0.05));
      expect(now.lines.length, lessThan(para.lines.length));
      expect(native.call('history', {'doc': info.doc})['steps'], [
        'Change font',
      ]);
      native.call('undo', {'doc': info.doc});
      final back = read(info.doc);
      expect(
        [for (final l in back.lines) (l.text, l.size)],
        [for (final l in m.lines) (l.text, l.size)],
      );
    });

    test('a few words set larger stay in their paragraph', () {
      final info = open('latex.pdf');
      final m = read(info.doc);
      final para = m.paras.firstWhere((p) => p.text.contains('Logging-while'));
      final from = para.text.indexOf('tools'), to = from + 'tools'.length;
      native.call('style', {
        'doc': info.doc,
        'page': 0,
        'line': para.lines.first,
        'from': from,
        'to': to,
        'size': 14,
      });
      final after = read(info.doc);
      final now = after.paras.firstWhere(
        (p) => p.text.contains('Logging-while'),
      );
      expect(now.text.replaceAll(' ', ''), para.text.replaceAll(' ', ''));
      expect(now.wraps, isTrue);
      // Its lines are still as large as most of their words.
      expect(
        after.lines[now.lines.first].size,
        closeTo(m.lines[para.lines.first].size, 0.05),
      );
    });

    test('words are set bold in a family of this computer', () {
      final families = [
        for (final f in native.call('fontList')['families'] as List) f as Json,
      ];
      expect(families, isNotEmpty);
      bool has(Json f, bool Function(String face) test) =>
          (f['faces'] as List).cast<String>().any(test);
      bool bold(String face) => face == 'bold';
      bool upright(String face) => face == 'upright';
      final family = families
          .where((f) => has(f, bold) && has(f, upright))
          .map((f) => f['family'] as String)
          .firstWhere(
            (name) => const {
              'Liberation Serif',
              'Times New Roman',
              'Arial',
              'DejaVu Sans',
              'Helvetica',
            }.contains(name),
            orElse: () => '',
          );
      if (family.isEmpty) {
        markTestSkipped('No well-known family with a bold face is here.');
        return;
      }
      final info = open('writer.pdf');
      final m = read(info.doc);
      final para = m.paras.firstWhere((p) => p.text.contains('We recommend'));
      final from = para.text.indexOf('recommend');
      final r = native.call('style', {
        'doc': info.doc,
        'page': 0,
        'line': para.lines.first,
        'from': from,
        'to': from + 'recommend'.length,
        'font': family,
        'bold': true,
      });
      expect(r['changed'], isTrue);
      expect((r['font'] as Json)['name'], contains('Bold'));
      final now = read(
        info.doc,
      ).paras.firstWhere((p) => p.text.contains('We recommend'));
      expect(now.text.replaceAll(' ', ''), para.text.replaceAll(' ', ''));
      // A family that is not here is said to be none.
      expect(
        () => native.call('style', {
          'doc': info.doc,
          'page': 0,
          'line': para.lines.first,
          'font': 'No Such Family At All',
        }),
        refuses('no-font'),
      );
    });

    test('new text, a picture and a signature go on a page and come off', () {
      final info = open('writer.pdf');
      final m = read(info.doc);
      final text = native.call('insertText', {
        'doc': info.doc,
        'page': 0,
        'x': 300,
        'y': 420,
        'width': 160,
        'text': 'Read again on the fourth of May, and the two figures agree.',
      });
      expect(text['changed'], isTrue);
      var now = read(info.doc);
      final added = [
        for (final l in now.lines)
          if (l.quad.bounds.left > 299 &&
              l.quad.bounds.top > 415 &&
              l.quad.bounds.top < 520)
            l,
      ];
      expect(added.length, greaterThan(1));
      expect(
        added.map((l) => l.text).join(' '),
        'Read again on the fourth of May, and the two figures agree.',
      );
      for (final l in added) {
        expect(l.quad.bounds.right, lessThan(461.5));
        expect(l.editable, isTrue);
      }
      // It is a paragraph like any other: more words wrap inside its width.
      final para = now.paraOf(added.first)!;
      expect(para.lines.length, added.length);

      final picture = native.call('insertImage', {
        'doc': info.doc,
        'page': 0,
        'path': data('red.png'),
        'x': 320,
        'y': 540,
        'width': 60,
      });
      final signature = native.call('insertImage', {
        'doc': info.doc,
        'page': 0,
        'path': data('blue.png'),
        'x': 100,
        'y': 720,
        'width': 150,
        'as': 'signature',
      });
      now = read(info.doc);
      expect(now.drawings.length, m.drawings.length + 2);
      final placed = now.drawings[picture['drawing'] as int].quad.bounds;
      expect(placed.left, closeTo(320, 0.1));
      expect(placed.top, closeTo(540, 0.1));
      expect(placed.width, closeTo(60, 0.1));
      expect(
        now.drawings[signature['drawing'] as int].quad.bounds.width,
        closeTo(150, 0.1),
      );

      native.call('place', {
        'doc': info.doc,
        'page': 0,
        'drawing': picture['drawing'],
        'box': [330, 550, 430, 600],
      });
      final sized = read(
        info.doc,
      ).drawings[picture['drawing'] as int].quad.bounds;
      expect(sized.toJson(), [
        closeTo(330, 0.1),
        closeTo(550, 0.1),
        closeTo(430, 0.1),
        closeTo(600, 0.1),
      ]);
      expect(native.call('history', {'doc': info.doc})['steps'], [
        'Insert text',
        'Insert picture',
        'Add signature',
        'Resize',
      ]);
      // All of it is in a saved copy.
      final copy = p.join(tmp.path, 'added.pdf');
      native.call('save', {'doc': info.doc, 'path': copy, 'copy': true});
      final again = DocInfo.fromJson(native.call('open', {'path': copy}));
      opened.add(again.doc);
      // A space is a plain space to whoever reads the file, in any font.
      expect(
        pageText(again.doc, 0).replaceAll('\n', ' '),
        contains('Read again on the fourth of May, and the two figures agree.'),
      );
      expect(read(again.doc).drawings.length, m.drawings.length + 2);
      // And each step comes off again, down to the page as it was.
      for (var i = 0; i < 4; i++) {
        native.call('undo', {'doc': info.doc});
      }
      final back = read(info.doc);
      expect(
        [for (final l in back.lines) l.text],
        [for (final l in m.lines) l.text],
      );
      expect(back.drawings.length, m.drawings.length);
    });

    test('new text takes letters its font lacks from another', () {
      final info = open('latex.pdf');
      expect(
        () => native.call('insertText', {
          'doc': info.doc,
          'page': 0,
          'x': 118,
          'y': 236,
          'text': '   ',
        }),
        refuses('bad-request'),
      );
      final Json r;
      try {
        r = native.call('insertText', {
          'doc': info.doc,
          'page': 0,
          'x': 118,
          'y': 236,
          'text': 'Reviewed 审阅',
        });
      } on EngineError catch (e) {
        // A computer with no Chinese font says so, and puts nothing there.
        expect(e.code, 'no-glyph');
        expect(native.call('history', {'doc': info.doc})['steps'], isEmpty);
        markTestSkipped('No font with Chinese letters is on this computer.');
        return;
      }
      expect(r['changed'], isTrue);
      // Whatever a reader makes of the room between the two fonts.
      expect(
        pageText(info.doc, 0).replaceAll(RegExp(r'\s'), ''),
        contains('Reviewed审阅'),
      );
    });
  });
}
