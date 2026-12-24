// What a PDF viewer lets a person add without changing the text: entries of
// the contents, and comments. Through the same binding the app uses (see
// engine_test.dart for what it needs), on made-up files.
import 'dart:convert';
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late PalimpsestNative native;
  late Directory tmp;
  final opened = <int>[];

  setUpAll(() => native = PalimpsestNative.load());
  setUp(() => tmp = Directory.systemTemp.createTempSync('palimpsest-comments'));
  tearDown(() {
    for (final doc in opened) {
      native.call('close', {'doc': doc});
    }
    opened.clear();
    tmp.deleteSync(recursive: true);
  });

  int open(String path, {String? password}) {
    final info = DocInfo.fromJson(
      native.call('open', {'path': path, 'password': ?password}),
    );
    opened.add(info.doc);
    return info.doc;
  }

  int saved(int doc) {
    final path = p.join(tmp.path, 'saved ${opened.length}.pdf');
    native.call('save', {'doc': doc, 'path': path, 'copy': true});
    return open(path);
  }

  Matcher refuses(String code) =>
      throwsA(isA<EngineError>().having((e) => e.code, 'code', code));

  group('the contents', () {
    List<OutlineItem> contents(int doc) => [
      for (final o in native.call('outline', {'doc': doc})['outline'] as List)
        OutlineItem.fromJson(o as Json),
    ];

    /// "One 1 (Two 2)": each entry with its page and what stands under it.
    String told(List<OutlineItem> items) => [
      for (final o in items)
        '${o.title} ${o.page + 1}'
            '${o.children.isEmpty ? '' : ' (${told(o.children)})'}',
    ].join(', ');

    int add(int doc, String title, int page, {int? under, int? after}) =>
        native.call('editContents', {
              'doc': doc,
              'add': {
                'title': title,
                'to': {'page': page, 'y': 40.0},
                'under': ?under,
                'after': ?after,
              },
            })['entry']
            as int;

    Json change(int doc, int entry, Json what) =>
        native.call('editContents', {'doc': doc, 'entry': entry, ...what});

    test('are made in a file that has none, moved, renamed and removed', () {
      final doc = open(data('journal.pdf'));
      expect(contents(doc), isEmpty);
      final one = add(doc, '  The\nmill ', 0);
      final two = add(doc, 'The moon — 月', 1, after: one);
      final sub = add(doc, 'Tides', 1, under: two);
      expect(told(contents(doc)), 'The mill 1, The moon — 月 2 (Tides 2)');
      expect(contents(doc).first.y, closeTo(40, 0.1));

      change(doc, sub, {
        'move': {'after': one},
      });
      expect(told(contents(doc)), 'The mill 1, Tides 2, The moon — 月 2');
      change(doc, one, {
        'move': {'under': two},
      });
      expect(told(contents(doc)), 'Tides 2, The moon — 月 2 (The mill 1)');
      expect(contents(doc).last.under, 1);
      // Under itself, or under what stands under it.
      for (final under in [two, one]) {
        expect(
          () => change(doc, two, {
            'move': {'under': under},
          }),
          refuses('bad-request'),
        );
      }
      change(doc, two, {
        'title': 'The moon',
        'to': {'page': 0, 'y': 90.0},
      });
      expect(told(contents(doc)), 'Tides 2, The moon 1 (The mill 1)');
      expect(told(contents(saved(doc))), 'Tides 2, The moon 1 (The mill 1)');

      final r = change(doc, two, {'remove': true});
      expect(told(contents(doc)), 'Tides 2');
      // No page has to be drawn again; the contents have to be read again.
      expect(r['touched'], isEmpty);
      expect(r['leads'], isTrue);
      expect(() => change(doc, one, {'title': 'x'}), refuses('no-item'));
      final back = native.call('undo', {'doc': doc});
      expect(back['leads'], isTrue);
      expect(told(contents(doc)), 'Tides 2, The moon 1 (The mill 1)');
      while (native.call('undo', {'doc': doc})['done'] == true) {}
      expect(contents(doc), isEmpty);
      expect(() => add(doc, ' ', 0), refuses('bad-request'));
    });

    test('of a file that has its own keep the numbers readers go by', () {
      final doc = open(data('links.pdf'));
      final had = contents(doc);
      expect(had.every((o) => o.entry > 0), isTrue);
      final first = had.first.entry;
      add(doc, 'Inserted', 0, after: first);
      add(doc, 'Within', 0, under: first);
      final now = contents(saved(doc));
      expect(now[1].title, 'Inserted');
      expect(now.first.children.map((o) => o.title), contains('Within'));
      expect([for (final o in now) o.title]..remove('Inserted'), [
        for (final o in had) o.title,
      ]);
    });

    test('an entry goes with the line it leads to', () {
      final path = p.join(tmp.path, 'lines.pdf');
      writePages(path, [
        [(50, 350, 'A heading'), (50, 250, 'Another one here')],
      ]);
      final doc = open(path);
      final model = PageModel.fromJson(
        native.call('model', {'doc': doc, 'page': 0}),
      );
      final line = model.lines.firstWhere((l) => l.text.startsWith('Another'));
      final top = line.quad.bounds.top;
      native.call('editContents', {
        'doc': doc,
        'add': {
          'title': 'Another',
          'to': {'page': 0, 'y': top - 2},
        },
      });
      native.call('move', {
        'doc': doc,
        'page': 0,
        'lines': [line.line],
        'dx': 0,
        'dy': 60,
      });
      expect(contents(doc).single.y, closeTo(top + 58, 0.5));
    });
  });

  group('comments', () {
    List<PageComment> comments(int doc, [int? page]) => [
      for (final c
          in native.call('comments', {'doc': doc, 'page': ?page})['comments']
              as List)
        PageComment.fromJson(c as Json),
    ];

    PageModel read(int doc, int page) =>
        PageModel.fromJson(native.call('model', {'doc': doc, 'page': page}));

    /// Marks the line of page [page] that starts with [words].
    Json mark(int doc, int page, String words, [Json more = const {}]) {
      final box = read(
        doc,
        page,
      ).lines.firstWhere((l) => l.text.startsWith(words)).quad.bounds;
      final y = (box.top + box.bottom) / 2;
      final s = native.call('select', {
        'doc': doc,
        'page': page,
        'a': [box.left + 1, y],
        'b': [box.right - 1, y],
      });
      return native.call('addComment', {
        'doc': doc,
        'kind': 'highlight',
        'parts': [
          {'page': page, 'quads': s['quads']},
        ],
        ...more,
      });
    }

    test('are put over words, changed, undone and saved', () {
      final doc = open(data('journal.pdf'));
      final lines = read(doc, 0).lines;
      final r = mark(doc, 0, 'level of the water', {
        'text': 'Is it?\nSee page 2 — 水',
        'author': 'Ann',
        'color': [0.5, 0.75, 1],
      });
      expect(r['touched'], [0]);
      final made = (r['made'] as List).single as Json;
      final one = comments(doc).single;
      expect(one.comment, made['comment']);
      expect(one.kind, 'highlight');
      expect(one.text, 'Is it?\nSee page 2 — 水');
      expect(one.says.author, 'Ann');
      expect(
        DateTime.now().difference(one.says.at!).inMinutes.abs(),
        lessThan(2),
      );
      expect(one.words, startsWith('level of the water rose'));
      expect(one.color!.$3, closeTo(1, 0.01));
      // It lies over its line and no further than its ends.
      final line = lines
          .firstWhere((l) => l.text.startsWith('level of'))
          .quad
          .bounds;
      expect(one.box.left, closeTo(line.left, 5));
      expect(one.box.right, closeTo(line.right, 5));
      expect(one.box.bottom - one.box.top, lessThan(16));
      // The text of the page is what it was.
      expect(
        [for (final l in read(doc, 0).lines) l.text],
        [for (final l in lines) l.text],
      );

      native.call('changeComment', {
        'doc': doc,
        'page': 0,
        'comment': one.comment,
        'text': 'It is',
        'color': [1, 0, 0],
      });
      expect(comments(doc, 0).single.text, 'It is');
      expect(comments(doc, 0).single.color, (1, 0, 0));
      final again = comments(saved(doc)).single;
      expect(
        (again.text, again.says.author, again.words),
        ('It is', 'Ann', one.words),
      );
      native.call('undo', {'doc': doc});
      expect(comments(doc).single.text, startsWith('Is it?'));
      native.call('removeComment', {
        'doc': doc,
        'page': 0,
        'comment': one.comment,
      });
      expect(comments(doc), isEmpty);
      native.call('undo', {'doc': doc});
      expect(comments(doc).single.text, startsWith('Is it?'));
    });

    test('the words of a tight line are read with their spaces', () {
      final doc = open(data('journal.pdf'));
      const words = 'those years, and the wheel turned faster';
      mark(doc, 0, words);
      expect(comments(doc).single.words, startsWith(words));
      // So are they when somebody looks for them, and copies them.
      final hits =
          native.call('search', {
                'doc': doc,
                'query': 'the wheel turned faster on',
              })['hits']
              as List;
      expect(hits, hasLength(1));
      final (:left, :top, :right, :bottom) = (
        left: comments(doc).single.boxes.first.left,
        top: comments(doc).single.boxes.first.top,
        right: comments(doc).single.boxes.first.right,
        bottom: comments(doc).single.boxes.first.bottom,
      );
      final copied = native.call('select', {
        'doc': doc,
        'page': 0,
        'a': [left + 1, (top + bottom) / 2],
        'b': [right - 1, (top + bottom) / 2],
      });
      expect(copied['text'], startsWith(words));
    });

    test('a mark is drawn, in its colour', () {
      final doc = open(data('journal.pdf'));
      int yellow() {
        final drawn = native.render(doc: doc, page: 0, scale: 1)!;
        var count = 0;
        for (var i = 0; i < drawn.rgba.length; i += 4) {
          if (drawn.rgba[i] > 230 && drawn.rgba[i + 2] < 120) count++;
        }
        return count;
      }

      expect(yellow(), 0);
      mark(doc, 0, 'level of the water');
      expect(yellow(), greaterThan(1000));
      native.call('undo', {'doc': doc});
      expect(yellow(), 0);
    });

    test('a note stays on the paper and can be moved', () {
      final doc = open(data('journal.pdf'));
      native.call('addComment', {
        'doc': doc,
        'kind': 'note',
        'page': 1,
        'x': 9999,
        'y': -50,
        'text': 'Here',
      });
      final note = comments(doc).single;
      final (w, h) = DocInfo.fromJson(
        native.call('info', {'doc': doc}),
      ).sizes[1];
      expect((note.page, note.kind, note.text), (1, 'note', 'Here'));
      expect(note.box.right, closeTo(w, 0.5));
      expect(note.box.top, closeTo(0, 0.5));
      native.call('changeComment', {
        'doc': doc,
        'page': 1,
        'comment': note.comment,
        'x': 100,
        'y': h + 50,
      });
      final now = comments(doc).single;
      expect(now.box.left, closeTo(100, 0.5));
      expect(now.box.bottom, closeTo(h, 0.5));
      expect(now.text, 'Here');
    });

    test('a note goes with the line it is beside', () {
      final path = p.join(tmp.path, 'lines.pdf');
      writePages(path, [
        [(50, 350, 'The first line'), (50, 250, 'The second line here')],
      ]);
      final doc = open(path);
      final line = read(
        doc,
        0,
      ).lines.firstWhere((l) => l.text.startsWith('The second'));
      final box = line.quad.bounds;
      native.call('addComment', {
        'doc': doc,
        'page': 0,
        'x': box.right + 30,
        'y': box.top - 4,
      });
      final before = comments(doc).single.box;
      native.call('move', {
        'doc': doc,
        'page': 0,
        'lines': [line.line],
        'dx': 20,
        'dy': 45,
      });
      var now = comments(doc).single.box;
      expect(now.top - before.top, closeTo(45, 0.1));
      expect(now.left - before.left, closeTo(20, 0.1));
      // The line goes; what was noted is kept.
      native.call('remove', {
        'doc': doc,
        'page': 0,
        'lines': [
          read(
            doc,
            0,
          ).lines.firstWhere((l) => l.text.startsWith('The second')).line,
        ],
      });
      now = comments(doc).single.box;
      expect(now.top - before.top, closeTo(45, 0.1));
    });

    test('those of other programs are read with their answers', () {
      final path = p.join(tmp.path, 'theirs.pdf');
      writePage(path, [(50, 300, 'Something to talk about')]);
      final text = File(path).readAsStringSync();
      final at = text.indexOf('/Annots [');
      final annots = [
        // A mark, an answer to it, an answer to that, and a tick.
        '<< /Type /Annot /Subtype /Highlight /Rect [50 296 170 310] '
            '/QuadPoints [50 310 170 310 50 296 170 296] /C [1 1 0] '
            '/T (Bea) /Contents (Really?) /M (D:20260301120000Z) >>',
        '<< /Type /Annot /Subtype /Text /Rect [50 296 70 310] /IRT 7 0 R '
            '/T (Cem) /Contents (Yes) >>',
        '<< /Type /Annot /Subtype /Text /Rect [50 296 70 310] /IRT 8 0 R '
            '/T (Bea) /Contents (Fine) >>',
        '<< /Type /Annot /Subtype /Text /Rect [50 296 70 310] /IRT 7 0 R '
            '/StateModel (Review) /State (Accepted) /Contents (Accepted) >>',
        '<< /Type /Annot /Subtype /Square /Rect [200 200 260 260] /F 128 '
            '/C [0 0 1] /Contents (This part) >>',
        '<< /Type /Annot /Subtype /Text /Rect [0 0 20 20] /F 2 '
            '/Contents (hidden) >>',
        '<< /Type /Annot /Subtype /Popup /Rect [0 0 90 90] /Parent 7 0 R >>',
      ];
      // The table of the file is no longer right; the engine finds the
      // objects itself.
      File(path).writeAsStringSync(
        text
            .replaceRange(
              at,
              text.indexOf(']', at) + 1,
              '/Annots [${[for (var i = 0; i < annots.length; i++) '${7 + i} 0 R'].join(' ')}]',
            )
            .replaceFirst('xref\n', () {
              return [
                for (final (i, a) in annots.indexed)
                  '${7 + i} 0 obj\n$a\nendobj\n',
              ].join();
            }()),
        encoding: ascii,
      );
      final doc = open(path);
      final found = comments(doc);
      expect(found.map((c) => c.kind), ['highlight', 'drawing']);
      expect(found.first.words, 'Something to talk about');
      expect(
        [for (final a in found.first.answers) (a.author, a.text)],
        [('Cem', 'Yes'), ('Bea', 'Fine')],
      );
      // One its maker locked is neither coloured nor removed.
      final locked = found.last;
      expect(locked.mayChange, isFalse);
      expect(
        () => native.call('removeComment', {
          'doc': doc,
          'page': 0,
          'comment': locked.comment,
        }),
        refuses('locked'),
      );
      native.call('changeComment', {
        'doc': doc,
        'page': 0,
        'comment': locked.comment,
        'text': 'That part',
      });
      expect(comments(doc).last.text, 'That part');
      // The mark goes with its answers and its window.
      native.call('removeComment', {
        'doc': doc,
        'page': 0,
        'comment': found.first.comment,
      });
      final left = comments(doc).single;
      expect(left.text, 'That part');
      expect(left.comment, lessThan(2));
    });

    test('a file whose owner forbids them takes none', () {
      final doc = open(data('enc-owner.pdf'));
      final info = DocInfo.fromJson(native.call('info', {'doc': doc}));
      Json note() =>
          native.call('addComment', {'doc': doc, 'page': 0, 'x': 50, 'y': 50});
      if (info.mayComment) {
        note();
        expect(comments(doc), hasLength(1));
      } else {
        expect(note, refuses('restricted'));
      }
      expect(
        () => native.call('editContents', {
          'doc': doc,
          'add': {
            'title': 'x',
            'to': {'page': 0},
          },
        }),
        info.mayArrange ? returnsNormally : refuses('restricted'),
      );
    });
  });
}
