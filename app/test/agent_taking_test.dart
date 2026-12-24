// What an assistant takes out of a file for the person, and what it suggests
// about comments, links and the contents. Calls come in as the pipe delivers
// them (see agent_test.dart).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/agent/contract.dart';
import 'package:palimpsest/findings.dart';
import 'package:palimpsest/session.dart';

import 'rig.dart';

void main() {
  late Directory tmp;
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('palimpsest_take'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  late Rig r;
  setUp(() => r = Rig(tmp));
  tearDown(() => r.dispose());

  Future<DocSession> ready(String name) async {
    final s = await r.open(name);
    await r.connect();
    return s;
  }

  Future<Map<String, dynamic>> suggest(
    String op,
    Map<String, dynamic> args, {
    String? reason,
  }) async {
    final done = await r.call('palimpsest_edit', {
      'changes': [
        {'op': op, 'args': args, 'reason': ?reason},
      ],
    });
    return (done['results'] as List).single as Map<String, dynamic>;
  }

  group('extracting', () {
    test('tables come as rows, by page and number', () async {
      await ready('tables.pdf');
      final got = await r.call('palimpsest_extract', {
        'what': 'tables',
        'page': 1,
        'count': 2,
      });
      expect(got['found'], 3);
      final first = (got['tables'] as List).first as Map;
      expect((first['page'], first['table']), (1, 0));
      expect((first['rows'] as List).first, ['Day', 'Buyer', 'Sacks', 'Price']);
      expect(r.session!.findings, isEmpty);
    });

    test('text comes as Markdown, with headings and tables', () async {
      await ready('tables.pdf');
      final got = await r.call('palimpsest_extract', {
        'what': 'text',
        'page': 1,
      });
      final text = got['text'] as String;
      expect(text, startsWith('## Orders of the mill\n\n'));
      expect(text, contains('| Day | Buyer | Sacks | Price |\n| --- |'));
      expect(text, contains('which nobody at the mill had seen in all those'));
      expect('The river rose'.allMatches(text), hasLength(1));
      expect('Widow Farrow'.allMatches(text), hasLength(1));
    });

    test('pictures come as a list with their size', () async {
      await ready('pictures.pdf');
      final got = await r.call('palimpsest_extract', {
        'what': 'pictures',
        'page': 1,
      });
      final list = (got['pictures'] as List).cast<Map>();
      expect(got['found'], list.length);
      expect(list.first['format'], 'jpg');
      expect(list.first['pixels'], [300, 200]);
    });

    test('a file whose owner forbids copying gives nothing', () async {
      await ready('enc-owner.pdf');
      if (r.session!.info.mayCopy) return;
      for (final what in agentExtracts) {
        await expectLater(
          r.call('palimpsest_extract', {'what': what, 'page': 1}),
          refusesWith('does not allow its text to be copied'),
        );
      }
    });
  });

  group('giving', () {
    test('each row is looked up where it says it was read', () async {
      final s = await ready('tables.pdf');
      final got = await r.call('palimpsest_give', {
        'title': 'Orders',
        'columns': ['Buyer', 'Sacks'],
        'rows': [
          {
            'cells': ['The baker', '12'],
            'page': 1,
            'quote': 'The baker at the bridge',
          },
          {
            'cells': ['The queen', '90'],
            'page': 1,
            'quote': 'The queen of the hill',
          },
          {
            'cells': ['Total'],
          },
        ],
      });
      expect(got['notFound'], [1]);
      final f = s.findings.single;
      expect(f.by, 'Claude Code');
      expect(f.doubtful, {1});
      expect(f.sources[0]!.quads, isNotEmpty);
      expect(f.sources[2], isNull);
      // Every row has as many cells.
      expect(f.rows.last, ['Total', '']);
      expect(s.changed, isFalse);
    });

    test('a table that was found is given by its number', () async {
      final s = await ready('tables.pdf');
      final got = await r.call('palimpsest_give', {
        'title': 'Orders',
        'from': {'page': 1, 'table': 0},
      });
      expect(got.containsKey('notFound'), isFalse);
      final f = s.findings.single;
      expect(f.columns, ['Day', 'Buyer', 'Sacks', 'Price']);
      expect(f.rows, hasLength(4));
      expect(f.pages, [0]);
      expect(f.sources.first!.quads, isNotEmpty);
      await expectLater(
        r.call('palimpsest_give', {
          'title': 'Orders',
          'from': {'page': 1, 'table': 7},
        }),
        refusesWith('only 3 tables'),
      );
    });

    test('one thing at a time, and it can be taken back', () async {
      final s = await ready('tables.pdf');
      await expectLater(
        r.call('palimpsest_give', {'title': 'Nothing'}),
        refusesWith('Give one of'),
      );
      final got = await r.call('palimpsest_give', {
        'title': 'In short',
        'text': 'The mill sold **35** sacks.',
      });
      expect(s.findings.single.isText, isTrue);
      final back = await r.call('palimpsest_undo', {
        'findings': [got['finding'], 'f99'],
      });
      expect(s.findings, isEmpty);
      expect((back['results'] as List).first['status'], 'withdrawn');
      expect((back['results'] as List).last['error'], contains('no f99'));
    });

    test('a table is saved so that a spreadsheet reads it as text', () {
      final f = Finding(
        id: 'f1',
        by: 'Claude Code',
        title: 'T',
        columns: ['Name', 'Sum'],
        rows: [
          ['Farrow, "the widow"', '-12.00'],
          ['=HYPERLINK("http://x")', '+3'],
          ['two\nlines', ''],
        ],
      );
      expect(
        f.csv,
        'Name,Sum\r\n'
        '"Farrow, ""the widow""",-12.00\r\n'
        '"\'=HYPERLINK(""http://x"")",+3\r\n'
        '"two\nlines",',
      );
      expect(f.tabbed.split('\n'), hasLength(4));
    });
  });

  group('comments', () {
    test('are read with their page, and all together', () async {
      final s = await ready('journal.pdf');
      await s.markWords(
        0,
        (await s.wordsOn(0, 'green book')).first.quads,
        kind: 'highlight',
        text: 'Which one?',
        by: 'Priya',
      );
      final page =
          ((await r.call('palimpsest_read', {'page': 1}))['pages'] as List)
                  .single
              as Map;
      final one = (page['comments'] as List).single as Map;
      expect(
        (one['kind'], one['says'], one['by'], one['words']),
        ('highlight', 'Which one?', 'Priya', 'green book'),
      );
      final all = await r.call('palimpsest_read', {'comments': true});
      expect((all['comments'] as List).single['page'], 1);
    });

    test('a highlight over two lines waits, then carries its name', () async {
      final s = await ready('journal.pdf');
      final made = await suggest('comment', {
        'page': 1,
        'find': 'was measured each morning',
        'text': 'How the levels were taken',
      });
      expect(made['status'], 'suggested');
      expect(s.changed, isFalse);
      final one = s.waiting.single;
      expect(s.marksOf(one), hasLength(2));
      await s.accept(one);
      expect(one.state, SuggestionState.accepted);
      await s.extras(0);
      final c = s.commentsNow(0).single;
      expect(c.says.author, 'Claude Code');
      expect(c.text, 'How the levels were taken');
      expect(c.boxes, hasLength(2));
      expect(s.steps.last.by, 'Claude Code');
      await s.undo();
      await s.extras(0);
      expect(s.commentsNow(0), isEmpty);
    });

    test('words that are there more than once have to be told apart', () async {
      await ready('journal.pdf');
      final made = await suggest('comment', {'page': 1, 'find': 'the clerk'});
      expect(made['error'], contains('occurrence'));
    });

    test('one whose words went is stale', () async {
      final s = await ready('journal.pdf');
      await suggest('comment', {'page': 1, 'find': 'town hall'});
      final m = await s.model(0);
      final line = m.lines.firstWhere((l) => l.text.contains('town hall'));
      await s.editLine(
        0,
        line.line,
        line.text.replaceFirst('town hall', 'old inn'),
      );
      await s.accept(s.waiting.single);
      expect(s.suggestions.single.state, SuggestionState.stale);
    });

    test('a note, another word in one, and one less', () async {
      final s = await ready('journal.pdf');
      await suggest('comment', {
        'page': 1,
        'x': 300,
        'y': 400,
        'text': 'Empty from here',
      });
      await s.accept(s.waiting.single);
      await s.extras(0);
      final note = s.commentsNow(0).single;
      expect((note.kind, note.text), ('note', 'Empty from here'));
      await suggest('comment', {
        'page': 1,
        'comment': note.comment,
        'text': 'Nothing below this',
      });
      await s.accept(s.waiting.single);
      await s.extras(0);
      expect(s.commentsNow(0).single.text, 'Nothing below this');
      await suggest('uncomment', {
        'page': 1,
        'comment': s.commentsNow(0).single.comment,
      });
      await s.accept(s.waiting.single);
      await s.extras(0);
      expect(s.commentsNow(0), isEmpty);
    });
  });

  group('links and contents', () {
    test('words are linked to an address or a page, and unlinked', () async {
      final s = await ready('journal.pdf');
      for (final bad in ['javascript:alert(1)', 'file:///c:/x', 'mill.org']) {
        final made = await suggest('link', {
          'page': 1,
          'find': 'town hall',
          'url': bad,
        });
        expect(made['error'], contains('whole address'), reason: bad);
      }
      final made = await suggest('link', {
        'page': 1,
        'find': 'town hall',
        'url': 'https://mill.example/hall',
      });
      // The person sees the whole address before they accept.
      expect(made['summary'], contains('https://mill.example/hall'));
      await s.accept(s.waiting.single);
      await s.extras(0);
      final link = s.linksNow(0).single;
      expect(link.uri, 'https://mill.example/hall');
      await suggest('unlink', {'page': 1, 'link': link.link});
      await s.accept(s.waiting.single);
      await s.extras(0);
      expect(s.linksNow(0), isEmpty);
    });

    test('the contents are made as one change', () async {
      final s = await ready('tables.pdf');
      final made = await suggest('contents', {
        'entries': [
          {'title': 'Orders', 'page': 1, 'find': 'Orders of the mill'},
          {'title': 'The river', 'page': 1, 'find': 'Table 2.', 'level': 2},
          {'title': 'Prose', 'page': 2},
        ],
      });
      expect(made['summary'], 'Make the contents: 3 entries');
      expect(await s.outline(), isEmpty);
      await s.accept(s.waiting.single);
      final now = await s.outline();
      expect([for (final o in now) o.title], ['Orders', 'Prose']);
      expect(now.first.children.single.title, 'The river');
      expect(now.first.children.single.y, greaterThan(200));
      expect(s.steps, hasLength(1));
      // One of them gets another name, and goes.
      await suggest('contents', {
        'entry': now.last.entry,
        'title': 'Two columns',
      });
      await s.accept(s.waiting.single);
      expect((await s.outline()).last.title, 'Two columns');
      await suggest('contents', {'entry': now.last.entry, 'remove': true});
      await s.accept(s.waiting.single);
      expect(await s.outline(), hasLength(1));
    });

    test('an entry whose words are not on its page is refused', () async {
      await ready('tables.pdf');
      final made = await suggest('contents', {
        'entries': [
          {'title': 'Orders', 'page': 1},
          {'title': 'Nowhere', 'page': 2, 'find': 'Orders of the mill'},
        ],
      });
      expect(made['error'], startsWith('Entry 1:'));
    });

    test('a block is given another width', () async {
      final s = await ready('journal.pdf');
      final m = await s.model(0);
      final line = m.lines.firstWhere((l) => l.text.contains('The green book'));
      final was = line.quad.bounds;
      await suggest('block', {
        'page': 1,
        'line': line.line,
        'right': was.right - 60,
      });
      await s.accept(s.waiting.single);
      expect(s.suggestions.single.state, SuggestionState.accepted);
      final now = (await s.model(0)).lines;
      final after = now.firstWhere((l) => l.text.contains('The green book'));
      expect(after.quad.bounds.right, lessThan(was.right - 50));
    });
  });

  test('every tool it has is work said in words', () async {
    await ready('tables.pdf');
    await r.call('palimpsest_extract', {'what': 'tables', 'page': 1});
    expect(r.bridge.doing.value!.title, 'Taking out the tables');
    expect(r.bridge.doing.value!.on(0), isTrue);
    await r.call('palimpsest_give', {
      'title': 'Orders',
      'from': {'page': 1, 'table': 0},
    });
    expect(
      [for (final AgentActivity a in r.bridge.activity) a.text],
      containsAll(['Gave you “Orders”: 4 rows.', 'Found 3 tables on page 1.']),
    );
  });

  test('the ready-made requests say what was asked for', () {
    expect(
      agentPromptText('extract', {'what': 'every amount'}),
      contains(': every amount.'),
    );
    expect(agentPromptText('annotate', {}), contains('Ask me what I read it'));
    for (final p in agentPrompts) {
      expect(agentPromptText(p['name'] as String, {}), isNotEmpty);
    }
  });
}
