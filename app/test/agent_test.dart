// What an assistant can and cannot do through the window, on real files
// with the real engine.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/agent/contract.dart';
import 'package:palimpsest/agent/doing.dart';
import 'package:palimpsest/agent/mcp.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/agent_task.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

late Directory tmp;

/// A window's worth of state without the window: settings, the bridge and
/// one open file.
class Rig {
  final settings = AppSettings.memory();
  final engine = DirectEngine();
  final pipe = NoPipe();
  late final AgentBridge bridge;
  DocSession? session;

  Rig() {
    bridge = AgentBridge(
      settings,
      transport: () => pipe,
      tick: const Duration(hours: 1),
    )..start();
  }

  Future<DocSession> open(String name, {String? password}) async {
    final s = await DocSession.open(engine, copyOf(tmp, name));
    if (password != null) await s.unlock(password);
    session?.dispose();
    session = s;
    bridge.session = s;
    return s;
  }

  /// Opens the file at [path] itself.
  Future<DocSession> openAt(String path) async {
    session?.dispose();
    return bridge.session = session = await DocSession.open(engine, path);
  }

  /// One call from the helper [client], as the pipe would deliver it.
  Future<Map<String, dynamic>> call(
    String tool, [
    Map<String, dynamic> arguments = const {},
    int client = 1,
    String? key,
    String? document,
  ]) => bridge.handle(
    client,
    jsonEncode({
      'tool': tool,
      'arguments': arguments,
      'key': ?key,
      'document': ?document,
    }),
  );

  /// Connects [client] as "Claude Code" and lets it in.
  Future<void> connect([int client = 1]) async {
    await call('palimpsest_connect', {'client': 'Claude Code'}, client);
    bridge.allow();
  }

  void dispose() {
    bridge.dispose();
    session?.dispose();
  }
}

Matcher refusesWith(String words) => throwsA(
  predicate(
    (Object e) =>
        '$e'.contains(words) || (e is StateError && e.message.contains(words)),
    'says "$words"',
  ),
);

void main() {
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('palimpsest_agent'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  late Rig r;
  setUp(() => r = Rig());
  tearDown(() => r.dispose());

  group('connection', () {
    test('an assistant waits to be allowed, and is told when it is', () async {
      await r.open('writer.pdf');
      final asked = await r.call('palimpsest_connect', {
        'client': 'Claude Code',
      });
      expect(asked['status'], 'awaiting_approval');
      expect(r.bridge.state, AgentState.waiting);
      expect(r.bridge.clientName, 'Claude Code');
      await expectLater(
        r.call('palimpsest_status'),
        refusesWith('Not connected'),
      );
      r.bridge.allow();
      final events = await r.call('palimpsest_wait', {
        'since': 0,
        'timeout': 0,
      });
      expect(
        (events['events'] as List).map((e) => (e as Map)['now']),
        contains('connected'),
      );
      expect((await r.call('palimpsest_status'))['document']['pages'], 1);
    });

    test('one that is not let in yet hears nothing of the file', () async {
      await r.open('writer.pdf');
      await r.call('palimpsest_connect', {'client': 'Claude Code'});
      await r.open('form.pdf');
      await r.session!.addText(0, 'New', x: 60, y: 60);
      final heard = await r.call('palimpsest_wait', {'since': 0, 'timeout': 0});
      expect(
        {for (final e in heard['events'] as List) (e as Map)['kind']},
        {'connection'},
      );
    });

    test('a declined host is refused without asking again', () async {
      await r.call('palimpsest_connect', {'client': 'Claude Code'});
      r.bridge.decline();
      await expectLater(
        r.call('palimpsest_connect', {'client': 'Claude Code'}),
        refusesWith('declined'),
      );
      expect(r.bridge.state, AgentState.listening);
    });

    test('a host that was set up attaches at once', () async {
      final key = r.settings.addHost('Desk assistant');
      final answer = await r.call(
        'palimpsest_connect',
        {'client': 'whatever it calls itself'},
        1,
        key,
      );
      expect(answer['status'], 'connected');
      expect(r.bridge.clientName, 'Desk assistant');
      expect(r.bridge.remembered, isTrue);
    });

    test('one assistant at a time', () async {
      await r.connect();
      await expectLater(
        r.call('palimpsest_connect', {'client': 'Another'}, 2),
        refusesWith('Another assistant'),
      );
    });

    test('the window says which file it holds', () async {
      final s = await r.open('book.pdf');
      await r.connect();
      expect(r.pipe.described!['document']['title'], s.name);
      expect(r.pipe.described!['assistant']['state'], 'connected');
    });

    test('a change meant for another file is refused; reads are not', () async {
      await r.open('writer.pdf');
      await r.connect();
      await expectLater(
        r.call(
          'palimpsest_edit',
          {
            'changes': [
              {
                'op': 'replace',
                'args': {'page': 1, 'find': 'second', 'replace': 'third'},
              },
            ],
          },
          1,
          null,
          'the-id-of-another-file',
        ),
        refusesWith('not the file this change was meant for'),
      );
      final status = await r.call(
        'palimpsest_status',
        {},
        1,
        null,
        'the-id-of-another-file',
      );
      expect(status['document']['name'], endsWith('writer.pdf'));
    });

    test('with no file open, status says so', () async {
      await r.connect();
      expect((await r.call('palimpsest_status'))['document'], isNull);
      await expectLater(
        r.call('palimpsest_read', {'page': 1}),
        refusesWith('No file is open'),
      );
    });
  });

  group('reading', () {
    test('read gives the text and the lines that can be changed', () async {
      await r.open('writer.pdf');
      await r.connect();
      final read = await r.call('palimpsest_read', {'page': 1});
      final page = (read['pages'] as List).single as Map;
      expect(page['page'], 1);
      expect(page['text'], contains('Quarterly report'));
      final lines = (page['lines'] as List).cast<Map>();
      expect(lines.first['line'], 0);
      expect(
        lines.any((l) => '${l['text']}'.contains('second quarter')),
        isTrue,
      );
      await expectLater(
        r.call('palimpsest_read', {'page': 99}),
        refusesWith('no page 99'),
      );
    });

    test('several pages, the contents, and a search', () async {
      await r.open('book.pdf');
      await r.connect();
      final read = await r.call('palimpsest_read', {'page': 2, 'count': 5});
      expect((read['pages'] as List).map((pg) => (pg as Map)['page']), [2, 3]);
      final outline = await r.call('palimpsest_read', {'outline': true});
      expect(
        (outline['outline'] as List).map((o) => (o as Map)['title']),
        contains('Chapter 2'),
      );
      final found = await r.call('palimpsest_search', {'text': 'chapter'});
      expect(found['found'], greaterThanOrEqualTo(3));
      expect((found['hits'] as List).map((h) => (h as Map)['page']).toSet(), {
        1,
        2,
        3,
      });
    });

    test('a page as a picture needs the person\'s leave', () async {
      await r.open('book.pdf');
      await r.connect();
      r.settings.sharePages = false;
      await expectLater(
        r.call('palimpsest_page', {'page': 1}),
        refusesWith('does not share pictures'),
      );
      r.settings.sharePages = true;
      final picture = await r.call('palimpsest_page', {'page': 1});
      expect(picture['imageMime'], 'image/png');
      final png = base64Decode(picture['imageBase64'] as String);
      expect(png.sublist(1, 4), 'PNG'.codeUnits);
      final part = await r.call('palimpsest_page', {
        'page': 1,
        'region': [0, 0, 0.5, 0.25],
      });
      expect(part['caption'], contains('a part of it'));
    });

    test('a locked file is not read, and no password is asked for', () async {
      final s = await r.open('enc-user.pdf');
      await r.connect();
      expect(s.locked, isTrue);
      final status = await r.call('palimpsest_status');
      expect(status['document']['locked'], isTrue);
      expect(status['notice'], contains('types its password in the window'));
      await expectLater(
        r.call('palimpsest_read', {'page': 1}),
        refusesWith('do not ask them to tell it to you'),
      );
      // The person types it; the assistant hears that the file is open.
      await s.unlock('boss');
      final events = await r.call('palimpsest_wait', {
        'since': 0,
        'timeout': 0,
      });
      expect(
        (events['events'] as List).any(
          (e) => (e as Map)['kind'] == 'document' && e['locked'] == false,
        ),
        isTrue,
      );
      expect(
        (await r.call('palimpsest_read', {'page': 1}))['pages'],
        isNotEmpty,
      );
    });

    test(
      'what a file\'s owner did not allow stays so for an assistant',
      () async {
        // Opened with the password that only opens it: no copying, no changes.
        await r.open('enc-user.pdf', password: 'open sesame');
        await r.connect();
        final status = await r.call('palimpsest_status');
        expect(status['document']['ownerAllows'], {
          'changes': false,
          'copyingText': false,
          'fillingForm': false,
        });
        await expectLater(
          r.call('palimpsest_read', {'page': 1}),
          refusesWith('does not allow its text to be copied out'),
        );
        await expectLater(
          r.call('palimpsest_search', {'text': 'the'}),
          refusesWith('does not allow its text to be copied out'),
        );
        final edit = await r.call('palimpsest_edit', {
          'changes': [
            {
              'op': 'text',
              'args': {'page': 1, 'line': 0, 'after': 'x'},
            },
          ],
        });
        expect(
          ((edit['results'] as List).single as Map)['error'],
          contains('does not allow changes'),
        );
      },
    );
  });

  test('nor is it shown, or told what line is picked', () async {
    final s = await r.open('enc-user.pdf', password: 'open sesame');
    r.settings.sharePages = true;
    await r.connect();
    await expectLater(
      r.call('palimpsest_page', {'page': 1}),
      refusesWith('does not allow its text to be copied out'),
    );
    final line = (await s.model(0)).lines.last;
    s.pick(PickedLine(0, line));
    expect(
      jsonEncode(await r.call('palimpsest_status')),
      isNot(contains(line.text)),
    );
    await expectLater(
      s.startTyping(0, line),
      throwsA(isA<Refused>()),
      reason: 'refused before the first key',
    );
  });

  group('what was asked for holds for the page as it was read', () {
    Future<Map> edit(String op, Map<String, dynamic> args) async =>
        ((await r.call('palimpsest_edit', {
                      'changes': [
                        {'op': op, 'args': args},
                      ],
                    }))['results']
                    as List)
                .single
            as Map;

    test('a second press on Accept changes nothing', () async {
      final s = await r.open('writer.pdf');
      await r.connect();
      await edit('add', {'page': 1, 'x': 60, 'y': 60, 'text': 'Once'});
      final waits = s.suggestions.single;
      await Future.wait([s.accept(waits), s.accept(waits)]);
      expect(waits.state, SuggestionState.accepted);
      expect(s.stepsStanding, 1);
    });

    test('of two lines that read the same the other is left alone', () async {
      final s = await r.open('writer.pdf');
      await s.addText(0, 'Total', x: 420, y: 60);
      await s.addText(0, 'Total', x: 420, y: 90);
      await r.connect();
      int second() => s
          .modelNow(0)!
          .lines
          .where((l) => l.text == 'Total')
          .reduce((a, b) => a.quad.bounds.top > b.quad.bounds.top ? a : b)
          .line;
      await s.model(0);
      final said = await edit('text', {
        'page': 1,
        'line': second(),
        'after': 'Sum',
      });
      expect(said['error'], isNull);
      await s.remove(0, lines: [second()]);
      final waits = s.suggestions.single;
      await s.accept(waits);
      expect(waits.state, SuggestionState.stale);
      expect(
        (await s.model(0)).lines.where((l) => l.text == 'Total'),
        hasLength(1),
      );
    });

    test('a change for a page that is another by now is refused', () async {
      final s = await r.open('writer.pdf');
      await r.connect();
      final read = (await s.model(0)).revision;
      await s.addText(0, 'New', x: 60, y: 60);
      expect(
        (await edit('text', {
          'page': 1,
          'line': 0,
          'after': 'x',
          'revision': read,
        }))['error'],
        contains('Read the page again'),
      );
      final now = (await s.model(0)).revision;
      expect(
        (await edit('text', {
          'page': 1,
          'line': 0,
          'after': 'x',
          'revision': now,
        }))['error'],
        isNull,
      );
    });

    test('a line is not taken by its number once it has another', () async {
      final s = await r.open('writer.pdf');
      final had = await s.model(0);
      final last = had.lines.last;
      // Asked for before the removal above it is done.
      final first = s.remove(0, lines: [had.lines.first.line]);
      final then = s.remove(0, lines: [last.line]);
      await first;
      await expectLater(then, throwsA(anything));
      expect((await s.model(0)).lines.map((l) => l.text), contains(last.text));
    });
  });

  group('suggestions', () {
    Future<DocSession> writer() async {
      final s = await r.open('writer.pdf');
      await r.connect();
      return s;
    }

    Map<String, dynamic> replace(String find, String put, {int? occurrence}) =>
        {
          'op': 'replace',
          'args': {
            'page': 1,
            'find': find,
            'replace': put,
            'occurrence': ?occurrence,
          },
          'reason': 'A test.',
        };

    test(
      'a change is a suggestion: nothing changes until it is accepted',
      () async {
        final s = await writer();
        final sent = await r.call('palimpsest_edit', {
          'changes': [replace('second quarter', 'third quarter')],
        });
        final result = (sent['results'] as List).single as Map;
        expect(result['status'], 'suggested');
        expect(result['summary'], 'Change “second quarter” to “third quarter”');
        expect(s.changed, isFalse);
        expect((await s.pageText(0))['text'], contains('second quarter'));
        final waiting = s.waiting.single;
        expect(waiting.by, 'Claude Code');
        expect(waiting.reason, 'A test.');

        await s.accept(waiting);
        expect(waiting.state, SuggestionState.accepted);
        expect((await s.pageText(0))['text'], contains('third quarter'));
        expect(s.lastStep?.by, 'Claude Code');
        final events = await r.call('palimpsest_wait', {
          'since': 0,
          'timeout': 0,
        });
        final decided = (events['events'] as List)
            .cast<Map>()
            .where((e) => e['kind'] == 'decided')
            .single;
        expect((decided['suggestions'] as List).single['now'], 'accepted');
        // Accepting is the person's decision, but not their own edit.
        expect(
          (events['events'] as List).where(
            (e) => (e as Map)['kind'] == 'person-edited',
          ),
          isEmpty,
        );
        // And it is theirs to undo.
        await s.undo();
        expect((await s.pageText(0))['text'], contains('second quarter'));
      },
    );

    test(
      'words that are not there, or are there twice, are not guessed',
      () async {
        final s = await writer();
        Future<String> errorOf(Map<String, dynamic> change) async =>
            (((await r.call('palimpsest_edit', {
                              'changes': [change],
                            }))['results']
                            as List)
                        .single
                    as Map)['error']
                as String;
        expect(
          await errorOf(replace('no such words here', 'x')),
          contains('is not on page 1 within one line'),
        );
        expect(await errorOf(replace('the', 'a')), contains('times'));
        // The third "the" on the page is one place.
        final sent = await r.call('palimpsest_edit', {
          'changes': [replace('the', 'a', occurrence: 2)],
        });
        expect((sent['results'] as List).single['status'], 'suggested');
        expect(s.waiting, hasLength(1));
      },
    );

    test(
      'changes are taken in order, and it stops at the first that fails',
      () async {
        final s = await writer();
        final sent = await r.call('palimpsest_edit', {
          'changes': [
            replace('second quarter', 'third quarter'),
            replace('no such words here', 'x'),
            replace('booklets', 'leaflets'),
          ],
        });
        final results = (sent['results'] as List).cast<Map>();
        expect(results, hasLength(2));
        expect(results[0]['status'], 'suggested');
        expect(results[1]['error'], isNotNull);
        expect(sent['notice'], contains('1 after it was not looked at'));
        expect(s.waiting, hasLength(1));
      },
    );

    test(
      'a suggestion whose line changed since is dropped, not forced',
      () async {
        final s = await writer();
        await r.call('palimpsest_edit', {
          'changes': [replace('second quarter', 'third quarter')],
        });
        final waiting = s.waiting.single;
        // The person rewrites that line themselves first.
        final line = (await s.model(
          0,
        )).lines.firstWhere((l) => l.text.contains('second quarter'));
        await s.editLine(
          0,
          line.line,
          line.text.replaceFirst('second quarter', 'fourth quarter'),
        );
        await s.accept(waiting);
        expect(waiting.state, SuggestionState.stale);
        expect(waiting.note, contains('changed since'));
        expect((await s.pageText(0))['text'], contains('fourth quarter'));
        final events = await r.call('palimpsest_wait', {
          'since': 0,
          'timeout': 0,
        });
        final kinds = [
          for (final e in events['events'] as List) (e as Map)['kind'],
        ];
        expect(kinds, containsAll(['person-edited', 'decided']));
      },
    );

    test(
      'the assistant takes back its own, and only while they wait',
      () async {
        final s = await writer();
        final sent = await r.call('palimpsest_edit', {
          'changes': [
            replace('second quarter', 'third quarter'),
            replace('booklets', 'leaflets'),
          ],
        });
        final ids = [
          for (final x in sent['results'] as List)
            (x as Map)['suggestion'] as String,
        ];
        await s.accept(s.suggestion(ids[1])!);
        final back = await r.call('palimpsest_undo', {
          'suggestions': [...ids, 's99'],
        });
        final results = (back['results'] as List).cast<Map>();
        expect(results[0]['status'], 'withdrawn');
        expect(results[1]['error'], contains('accepted already'));
        expect(results[2]['error'], contains('no suggestion s99'));
        expect(s.waiting, isEmpty);
        expect((await s.pageText(0))['text'], contains('leaflets'));
      },
    );

    test(
      'a dismissed suggestion is reported, and leaves the page alone',
      () async {
        final s = await writer();
        await r.call('palimpsest_edit', {
          'changes': [replace('second quarter', 'third quarter')],
        });
        s.dismiss(s.waiting.single);
        final events = await r.call('palimpsest_wait', {
          'since': 0,
          'timeout': 0,
        });
        final decided = (events['events'] as List)
            .cast<Map>()
            .where((e) => e['kind'] == 'decided')
            .single;
        expect((decided['suggestions'] as List).single['now'], 'dismissed');
        expect(s.changed, isFalse);
      },
    );

    test('a whole line, a removal and a move', () async {
      final s = await writer();
      final model = await s.model(0);
      final heading = model.lines.first;
      final sent = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'text',
            'args': {
              'page': 1,
              'line': heading.line,
              'before': heading.text,
              'after': 'Quarterly report on the archive project',
            },
          },
          {
            'op': 'move',
            'args': {'page': 1, 'line': 1, 'dx': 0, 'dy': 6},
          },
        ],
      });
      expect((sent['results'] as List).map((x) => (x as Map)['status']), [
        'suggested',
        'suggested',
      ]);
      // The line as the assistant read it has to be the line that is there.
      final wrong = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'text',
            'args': {
              'page': 1,
              'line': heading.line,
              'before': 'Something else entirely',
              'after': 'x',
            },
          },
        ],
      });
      expect((wrong['results'] as List).single['error'], contains('now reads'));
      for (final g in s.waiting) {
        await s.accept(g);
      }
      final after = await s.model(0);
      expect(after.lines.first.text, 'Quarterly report on the archive project');
      expect(
        after.lines[1].quad.bounds.top,
        closeTo(model.lines[1].quad.bounds.top + 6, 0.2),
      );
    });

    test('a paragraph is rewritten, set in a size and moved, whole', () async {
      final s = await writer();
      final model = await s.model(0);
      final read = await r.call('palimpsest_read', {'page': 1});
      // Read says which lines read on from one to the next.
      final paragraphs = ((read['pages'] as List).single as Map)['paragraphs'];
      final para = model.paras.firstWhere(
        (p) => p.text.contains('We recommend'),
      );
      expect(
        (paragraphs as List).map((x) => (x as Map)['lines']),
        contains(para.lines),
      );
      final after = para.text.replaceFirst(
        'We recommend',
        'After two quarters of steady figures, we recommend',
      );
      final sent = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'paragraph',
            'args': {'page': 1, 'line': para.lines.first, 'after': after},
          },
        ],
      });
      expect((sent['results'] as List).single['status'], 'suggested');
      expect(s.changed, isFalse);
      await s.accept(s.waiting.single);
      var now = await s.model(0);
      var changed = now.paras.firstWhere(
        (p) => p.text.contains('steady figures'),
      );
      expect(changed.text.replaceAll(' ', ''), after.replaceAll(' ', ''));
      expect(s.lastStep?.by, 'Claude Code');

      // The whole paragraph a little smaller, then moved as one.
      await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'font',
            'args': {'page': 1, 'line': changed.lines.first, 'size': 10},
          },
        ],
      });
      expect(s.waiting.single.summary, contains('10.0 pt'));
      await s.accept(s.waiting.single);
      now = await s.model(0);
      changed = now.paras.firstWhere((p) => p.text.contains('steady figures'));
      expect(now.lines[changed.lines.first].size, closeTo(10, 0.05));
      final tops = [
        for (final i in changed.lines) now.lines[i].quad.bounds.top,
      ];
      await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'move',
            'args': {
              'page': 1,
              'line': changed.lines.last,
              'paragraph': true,
              'dx': 6,
              'dy': 2,
            },
          },
        ],
      });
      expect(s.waiting.single.summary, startsWith('Move the paragraph'));
      await s.accept(s.waiting.single);
      now = await s.model(0);
      final moved = now.paras.firstWhere(
        (p) => p.text.contains('steady figures'),
      );
      expect(
        [for (final i in moved.lines) now.lines[i].quad.bounds.top],
        [for (final top in tops) closeTo(top + 2, 0.2)],
      );

      // A font that is not on this computer is said to be none, before
      // anything is suggested.
      final wrong = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'font',
            'args': {
              'page': 1,
              'line': moved.lines.first,
              'font': 'No Such Family At All',
            },
          },
        ],
      });
      expect(
        (wrong['results'] as List).single['error'],
        contains('no font family called'),
      );
    });

    test('text and a picture are added, and a picture sized', () async {
      final s = await writer();
      final model = await s.model(0);
      final sent = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'add',
            'args': {
              'page': 1,
              'x': 300,
              'y': 420,
              'text': 'Checked against the log book.',
              'size': 9,
            },
            'reason': 'The note the person asked for.',
          },
          {
            'op': 'place',
            'args': {
              'page': 1,
              'x': 320,
              'y': 450,
              'path': data('red.png'),
              'width': 40,
            },
          },
        ],
      });
      expect((sent['results'] as List).map((x) => (x as Map)['status']), [
        'suggested',
        'suggested',
      ]);
      expect(s.changed, isFalse);
      for (final g in s.waiting) {
        await s.accept(g);
      }
      var now = await s.model(0);
      final added = now.lines.firstWhere(
        (l) => l.text == 'Checked against the log book.',
      );
      expect(added.quad.bounds.left, closeTo(300, 1.5));
      expect(added.size, closeTo(9, 0.05));
      expect(now.drawings.length, model.drawings.length + 1);
      expect(s.steps.map((n) => (n.what, n.by)), [
        ('Added text', 'Claude Code'),
        ('Added a picture', 'Claude Code'),
      ]);
      // What an assistant places is a picture; the tool the person has in
      // hand stays as it was.
      expect(s.tool, Tool.read);

      final picture = now.drawings.last;
      await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'resize',
            'args': {
              'page': 1,
              'drawing': picture.drawing,
              'box': [320, 450, 400, 510],
            },
          },
        ],
      });
      await s.accept(s.waiting.single);
      now = await s.model(0);
      expect(now.drawings[picture.drawing].quad.bounds.toJson(), [
        closeTo(320, 0.1),
        closeTo(450, 0.1),
        closeTo(400, 0.1),
        closeTo(510, 0.1),
      ]);

      // A place off the page, and a picture that is not a file, are refused.
      final wrong = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'add',
            'args': {'page': 1, 'x': 4000, 'y': 10, 'text': 'x'},
          },
        ],
      });
      expect((wrong['results'] as List).single['error'], contains('top left'));
      final none = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'place',
            'args': {'page': 1, 'x': 10, 'y': 10, 'path': 'signature.png'},
          },
        ],
      });
      expect((none['results'] as List).single['error'], contains('full path'));
    });

    test('no tool of the assistant\'s places a signature', () {
      final edit = agentTools.firstWhere((t) => t['name'] == 'palimpsest_edit');
      expect(agentEditOps, isNot(contains('signature')));
      expect(edit['description'], contains('never place a picture as one'));
      expect(agentInstructions, contains('A signature is the person\'s own'));
    });

    test(
      'a picture is moved, replaced and removed on the person\'s word',
      () async {
        final s = await r.open('book.pdf');
        await r.connect();
        final model = await s.model(0);
        final picture = model.drawings.firstWhere((d) => d.isImage);
        final sent = await r.call('palimpsest_edit', {
          'changes': [
            {
              'op': 'picture',
              'args': {
                'page': 1,
                'drawing': picture.drawing,
                'path': data('blue.png'),
              },
            },
          ],
        });
        expect((sent['results'] as List).single['status'], 'suggested');
        final bad = await r.call('palimpsest_edit', {
          'changes': [
            {
              'op': 'picture',
              'args': {'page': 1, 'drawing': picture.drawing, 'path': 'x.png'},
            },
          ],
        });
        expect((bad['results'] as List).single['error'], contains('full path'));
        await s.accept(s.waiting.single);
        expect(s.lastStep?.what, 'Replaced a picture');
        await r.call('palimpsest_edit', {
          'changes': [
            {
              'op': 'remove',
              'args': {'page': 1, 'drawing': picture.drawing},
            },
          ],
        });
        await s.accept(s.waiting.single);
        expect((await s.model(0)).drawings.length, model.drawings.length - 1);
      },
    );

    test('a form is filled in field by field', () async {
      final s = await r.open('form.pdf');
      await r.connect();
      final read = await r.call('palimpsest_read', {'page': 1});
      final fields = (((read['pages'] as List).single as Map)['fields'] as List)
          .cast<Map>();
      expect(
        fields.map((f) => f['field']),
        containsAll(['name', 'agree', 'city']),
      );
      final sent = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'fill',
            'args': {'page': 1, 'field': 'name', 'value': 'Ada Lovelace'},
          },
          {
            'op': 'fill',
            'args': {'page': 1, 'field': 'agree', 'on': true},
          },
          {
            'op': 'fill',
            'args': {'page': 1, 'field': 'city', 'value': 'Taipei'},
          },
        ],
      });
      expect((sent['results'] as List), hasLength(3));
      final bad = await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'fill',
            'args': {'page': 1, 'field': 'city', 'value': 'Atlantis'},
          },
        ],
      });
      expect((bad['results'] as List).single['error'], contains('one of'));
      for (final g in s.waiting) {
        await s.accept(g);
      }
      await s.extras(0);
      final now = {for (final f in s.fieldsNow(0)) f.name: f};
      expect(now['name']!.value, 'Ada Lovelace');
      expect(now['agree']!.on, isTrue);
      expect(now['city']!.value, 'Taipei');
    });
  });

  group('files', () {
    test(
      'of the buttons of a group, the one that is named is ticked',
      () async {
        final path = p.join(tmp.path, 'group.pdf');
        String button(String state, int x) =>
            '<< /Type /Annot /Subtype /Widget /Parent 4 0 R /F 4 '
            '/Rect [$x 300 ${x + 12} 312] /AS /Off '
            '/AP << /N << /$state 7 0 R /Off 7 0 R >> >> >>';
        writeObjects(path, [
          '<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>',
          '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
          '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 400] '
              '/Annots [5 0 R 6 0 R] >>',
          '<< /FT /Btn /Ff 49152 /T (size) /V /Off /Kids [5 0 R 6 0 R] >>',
          button('Small', 50),
          button('Large', 90),
          '<< /Type /XObject /Subtype /Form /BBox [0 0 12 12] /Length 0 >>\n'
              'stream\n\nendstream',
        ]);
        final s = await r.openAt(path);
        await r.connect();
        final read = await r.call('palimpsest_read', {'page': 1});
        final fields =
            (((read['pages'] as List).single as Map)['fields'] as List)
                .cast<Map>();
        expect(fields.map((f) => (f['field'], f['nth'])), [
          ('size', 0),
          ('size', 1),
        ]);
        Future<Map> tick(Map<String, dynamic> which) async =>
            ((await r.call('palimpsest_edit', {
                          'changes': [
                            {
                              'op': 'fill',
                              'args': {
                                'page': 1,
                                'field': 'size',
                                'on': true,
                                ...which,
                              },
                            },
                          ],
                        }))['results']
                        as List)
                    .single
                as Map;
        expect((await tick({}))['error'], contains('Say which with nth'));
        expect((await tick({'nth': 1}))['error'], isNull);
        await s.accept(s.waiting.single);
        await s.extras(0);
        expect(s.fieldsNow(0).map((f) => f.on), [false, true]);
      },
    );

    test('save writes a copy beside the original, never over it', () async {
      final s = await r.open('writer.pdf');
      await r.connect();
      await r.call('palimpsest_edit', {
        'changes': [
          {
            'op': 'replace',
            'args': {'page': 1, 'find': 'booklets', 'replace': 'leaflets'},
          },
        ],
      });
      await s.accept(s.waiting.single);
      final original = File(s.path).readAsBytesSync();
      final saved = await r.call('palimpsest_save');
      final copy = saved['saved'] as String;
      expect(p.dirname(copy), p.dirname(s.path));
      expect(p.basename(copy), endsWith(' (edited).pdf'));
      expect(File(s.path).readAsBytesSync(), original);
      // The window still has its unsaved change, on its own file.
      expect(s.changed, isTrue);
      expect(s.path, isNot(copy));
      final native = PalimpsestNative.load();
      final again = native.call('open', {'path': copy});
      expect(
        native.call('text', {'doc': again['doc'], 'page': 0})['text'],
        contains('leaflets'),
      );
      native.call('close', {'doc': again['doc']});
      // A second copy gets a name of its own.
      expect(
        p.basename((await r.call('palimpsest_save'))['saved'] as String),
        endsWith(' (edited 2).pdf'),
      );
      await expectLater(
        r.call('palimpsest_save', {'name': p.basename(s.path)}),
        refusesWith('That is the original'),
      );
      await expectLater(
        r.call('palimpsest_save', {'name': r'..\elsewhere.pdf'}),
        refusesWith('plain file name'),
      );
      await expectLater(
        r.call('palimpsest_save', {'name': p.basename(copy)}),
        refusesWith('already a file'),
      );
    });

    test('open asks the window, which refuses over unsaved changes', () async {
      final s = await r.open('writer.pdf');
      await r.connect();
      final asked = <String>[];
      r.bridge.opener = (path) async {
        if (r.session!.changed) {
          throw const Refused('It has changes that are not saved.');
        }
        asked.add(path);
        await r.open('book.pdf');
      };
      final line = (await s.model(0)).lines.firstWhere((l) => l.editable);
      await s.editLine(0, line.line, '${line.text} x');
      await expectLater(
        r.call('palimpsest_open', {'path': data('book.pdf')}),
        refusesWith('not saved'),
      );
      await s.undo();
      final opened = await r.call('palimpsest_open', {
        'path': data('book.pdf'),
      });
      expect(asked, [data('book.pdf')]);
      expect(opened['opened'], endsWith('book.pdf'));
      expect((await r.call('palimpsest_status'))['document']['pages'], 3);
    });
  });

  group('what the assistant is on', () {
    test('every call is work of a kind, said in words, with its place', () {
      AgentDoing of(String tool, Map<String, dynamic> args) =>
          AgentDoing.of(tool, args, onScreen: 2, pageCount: 10);
      final read = of('palimpsest_read', {'page': 4, 'count': 3});
      expect(read.title, 'Reading the text');
      expect(read.task, AgentTask.reading);
      expect(read.where, 'Pages 4–6');
      expect(of('palimpsest_read', {'onScreen': true}).where, 'Page 3');
      final search = of('palimpsest_search', {'text': 'boundary'});
      expect(search.task, AgentTask.checking);
      expect(search.where, '“boundary”');
      final edit = of('palimpsest_edit', {
        'changes': [
          {
            'op': 'replace',
            'args': {'page': 2},
          },
          {
            'op': 'replace',
            'args': {'page': 9},
          },
        ],
      });
      expect(edit.title, 'Suggesting changes');
      expect(edit.inWords, 'page 2 and 1 more');
      expect(of('palimpsest_page', {'page': 99}).pages, isEmpty);
    });

    test(
      'it shows from a call until a moment after, and the list says what',
      () async {
        await r.open('writer.pdf');
        await r.connect();
        r.bridge.workLinger = const Duration(milliseconds: 50);
        await r.call('palimpsest_read', {'page': 1});
        expect(r.bridge.doing.value?.title, 'Reading the text');
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(r.bridge.doing.value, isNull);
        await r.call('palimpsest_edit', {
          'changes': [
            {
              'op': 'replace',
              'args': {'page': 1, 'find': 'booklets', 'replace': 'leaflets'},
            },
          ],
        });
        expect(r.bridge.activity.first.text, 'Suggested 1 change on page 1.');
        expect(r.bridge.activity.first.task, AgentTask.writing);
      },
    );
  });

  group('MCP', () {
    test('a host session: initialize, list, call, refuse', () async {
      await r.open('writer.pdf');
      final server = AgentMcp(
        (tool, args) =>
            r.bridge.handle(7, jsonEncode({'tool': tool, 'arguments': args})),
      );
      addTearDown(server.close);
      Future<Map<String, dynamic>?> send(Map<String, dynamic> m) =>
          server.handle(jsonEncode({'jsonrpc': '2.0', ...m}));

      expect(
        (await send({'id': 1, 'method': 'tools/list'}))!['error']['code'],
        -32002,
      );
      final init = await send({
        'id': 2,
        'method': 'initialize',
        'params': {
          'protocolVersion': agentProtocolVersion,
          'capabilities': <String, dynamic>{},
          'clientInfo': {'name': 'test'},
        },
      });
      expect(init!['result']['serverInfo']['name'], 'palimpsest');
      expect(init['result']['instructions'], contains('every change you send'));
      await send({'method': 'notifications/initialized'});
      final tools =
          (await send({'id': 3, 'method': 'tools/list'}))!['result']['tools']
              as List;
      expect(tools.map((t) => (t as Map)['name']), [
        'palimpsest_connect',
        'palimpsest_windows',
        'palimpsest_status',
        'palimpsest_open',
        'palimpsest_read',
        'palimpsest_search',
        'palimpsest_page',
        'palimpsest_edit',
        'palimpsest_undo',
        'palimpsest_show',
        'palimpsest_wait',
        'palimpsest_save',
      ]);

      final connect = await send({
        'id': 4,
        'method': 'tools/call',
        'params': {
          'name': 'palimpsest_connect',
          'arguments': {'client': 'Host'},
        },
      });
      expect(
        connect!['result']['structuredContent']['status'],
        'awaiting_approval',
      );
      r.bridge.allow();
      final read = await send({
        'id': 5,
        'method': 'tools/call',
        'params': {
          'name': 'palimpsest_read',
          'arguments': {'page': 999},
        },
      });
      expect(read!['result']['isError'], isTrue);
      expect(read['result']['content'][0]['text'], contains('no page 999'));
      final unknown = await send({
        'id': 6,
        'method': 'tools/call',
        'params': {
          'name': 'palimpsest_read',
          'arguments': {'page': 1, 'password': 'x'},
        },
      });
      expect(
        unknown!['result']['content'][0]['text'],
        contains('unknown property "password"'),
      );
      final prompt = await send({
        'id': 7,
        'method': 'prompts/get',
        'params': {
          'name': 'proofread',
          'arguments': {'from': '4', 'to': '6'},
        },
      });
      expect(
        prompt!['result']['messages'][0]['content']['text'],
        contains('pages 4 to 6'),
      );
      final resource = await send({
        'id': 8,
        'method': 'resources/read',
        'params': {'uri': 'palimpsest://status'},
      });
      expect(
        jsonDecode(resource!['result']['contents'][0]['text'] as String),
        containsPair('onScreen', 1),
      );
      final bad = await server.handle(
        '{"jsonrpc":"2.0","id":8,"id":9,"method":"ping"}',
      );
      expect(bad!['error']['code'], -32700);
    });

    test('a page picture becomes MCP image content with its caption', () {
      final result = toolResult({
        'imageBase64': 'AAAA',
        'imageMime': 'image/png',
        'caption': 'Page 2',
      });
      expect(result['content'][0]['type'], 'image');
      expect(result['content'][0]['mimeType'], 'image/png');
      expect(result['content'][1]['text'], 'Page 2');
    });

    test('every tool says what it takes, and nothing else gets through', () {
      for (final tool in agentTools) {
        final schema = tool['inputSchema'] as Map<String, dynamic>;
        expect(
          schema['additionalProperties'],
          isFalse,
          reason: '${tool['name']}',
        );
        expect(
          () => validateAgentArguments(schema, {'surprise': 1}),
          throwsFormatException,
          reason: '${tool['name']}',
        );
      }
      expect(agentToolChanges('palimpsest_edit'), isTrue);
      expect(agentToolChanges('palimpsest_save'), isTrue);
      expect(agentToolChanges('palimpsest_read'), isFalse);
      expect(agentToolChanges('palimpsest_connect'), isFalse);
    });
  });
}
