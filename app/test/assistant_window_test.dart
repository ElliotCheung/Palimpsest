// How the window shows an assistant's work: suggestions gone through one after
// another at the foot of the pages, what it took out of the file beside them,
// and where it is reading.
import 'dart:convert';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/shell.dart';
import 'package:paper_clay/agent.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

void main() {
  late Directory tmp;
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('palimpsest_win'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  /// A window on [file] with an assistant let in, and a way to call as it.
  Future<
    (
      AppShellState,
      AgentBridge,
      Future<Map<String, dynamic>> Function(String, Map<String, dynamic>),
    )
  >
  desk(WidgetTester tester, String file) async {
    final settings = AppSettings.memory();
    final bridge = AgentBridge(
      settings,
      transport: NoPipe.new,
      tick: const Duration(hours: 1),
    )..start();
    // The marks move for as long as it is at work; here it is done at once.
    bridge.workLinger = Duration.zero;
    final shell = await openShell(
      tester,
      file: copyOf(tmp, file),
      settings: settings,
      bridge: bridge,
    );
    Future<Map<String, dynamic>> call(String tool, Map<String, dynamic> a) =>
        bridge.handle(1, jsonEncode({'tool': tool, 'arguments': a}));
    await call('palimpsest_connect', {'client': 'Claude Code'});
    bridge.allow();
    await tester.pumpAndSettle();
    return (shell, bridge, call);
  }

  Map<String, dynamic> change(String op, Map<String, dynamic> args) => {
    'op': op,
    'args': args,
  };

  final start = find.byKey(const ValueKey('review-start'));
  final bar = find.byKey(const ValueKey('review'));
  final accept = find.byKey(const ValueKey('review-accept'));
  final dismiss = find.byKey(const ValueKey('review-dismiss'));

  testWidgets('suggestions are gone through at the foot of the pages', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'journal.pdf');
    final s = shell.session!;
    await call('palimpsest_edit', {
      'changes': [
        change('comment', {'page': 1, 'find': 'town hall', 'text': 'Where?'}),
        change('replace', {
          'page': 1,
          'find': 'each morning',
          'replace': 'every day',
        }),
        change('comment', {'page': 1, 'find': 'a full moon'}),
      ],
    });
    await tester.pumpAndSettle();
    // It says that they wait, and moves nothing by itself.
    expect(start, findsOneWidget);
    expect(find.text('Claude Code suggests 3 changes'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('review-go')));
    await tester.pumpAndSettle();
    // In the order of the page: down one column, and by height.
    expect(find.text('1 of 3'), findsOneWidget);
    expect(find.descendant(of: bar, matching: find.text('Accept')), findsOne);
    final order = <String>[];
    for (var i = 0; i < 3; i++) {
      order.add(
        s.waiting
            .firstWhere(
              (g) => find
                  .descendant(of: bar, matching: find.text(g.summary))
                  .evaluate()
                  .isNotEmpty,
            )
            .kind,
      );
      await tester.tap(i == 1 ? dismiss : accept);
      await tester.pumpAndSettle();
    }
    expect(order, hasLength(3));
    expect(bar, findsNothing);
    expect(s.waiting, isEmpty);
    expect(s.steps, hasLength(2));
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('put off, they do not come up again, and new ones do', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'journal.pdf');
    Future<void> suggest(String find) async {
      await call('palimpsest_edit', {
        'changes': [
          change('comment', {'page': 1, 'find': find}),
        ],
      });
      await tester.pumpAndSettle();
    }

    await suggest('town hall');
    await tester.tap(find.byTooltip('Look at them later'));
    await tester.pumpAndSettle();
    expect(start, findsNothing);
    expect(shell.session!.waiting, hasLength(1));
    // They are a press away in the sidebar.
    await tester.tap(find.text('Suggestion on page 1'));
    await tester.pumpAndSettle();
    expect(bar, findsOneWidget);
    await tester.tap(find.byTooltip('Look at them later'));
    await tester.pumpAndSettle();
    await suggest('a full moon');
    expect(start, findsOneWidget);
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('the keys go through them too, and never while text is typed', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'journal.pdf');
    final s = shell.session!;
    await call('palimpsest_edit', {
      'changes': [
        change('comment', {'page': 1, 'find': 'town hall'}),
        change('comment', {'page': 1, 'find': 'a full moon'}),
      ],
    });
    await tester.pumpAndSettle();
    Future<void> press(LogicalKeyboardKey with_, LogicalKeyboardKey key) async {
      await tester.sendKeyDownEvent(with_);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(with_);
      await tester.pumpAndSettle();
    }

    // Nothing is accepted that was not looked at.
    await press(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.enter);
    expect(s.waiting, hasLength(2));
    await press(LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowDown);
    expect(find.text('1 of 2'), findsOneWidget);
    await press(LogicalKeyboardKey.altLeft, LogicalKeyboardKey.arrowDown);
    expect(find.text('2 of 2'), findsOneWidget);
    await press(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.enter);
    expect(s.waiting, hasLength(1));
    s.tool = Tool.edit;
    final line = s
        .modelNow(0)!
        .lines
        .firstWhere((l) => l.text.contains('green book'));
    await s.startTyping(0, line);
    await tester.pumpAndSettle();
    await press(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.enter);
    expect(s.waiting, hasLength(1));
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('a table opens beside the pages, and a row shows its place', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'tables.pdf');
    final s = shell.session!;
    await call('palimpsest_give', {
      'title': 'Who bought',
      'columns': ['Buyer', 'Sacks'],
      'rows': [
        {
          'cells': ['The baker', '12'],
          'page': 1,
          'quote': 'The baker at the bridge',
        },
        {
          'cells': ['The clerk', '7'],
          'page': 2,
          'quote': 'a sack for the clerk',
        },
      ],
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('Who bought'));
    await tester.pumpAndSettle();
    expect(find.text('The baker'), findsOneWidget);
    expect(find.textContaining('rests on words that are not'), findsWidgets);
    await tester.tap(find.text('Page 1'));
    await tester.pumpAndSettle();
    expect((s.picked! as PickedText).text, 'The baker at the bridge');
    expect((s.picked! as PickedText).quads, isNotEmpty);
    // The table is still there, and the pages are too.
    expect(find.text('The clerk'), findsOneWidget);
    expect(find.byKey(const ValueKey('page-0')), findsOneWidget);

    // Copy and save.
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await tester.tap(find.byKey(const ValueKey('panel-copy')));
    await tester.pumpAndSettle();
    expect(copied, 'Buyer\tSacks\nThe baker\t12\nThe clerk\t7');
    final to = p.join(tmp.path, 'out');
    shell.findingTarget = (suggested, ending) async {
      expect((suggested, ending), ('Who bought.csv', 'csv'));
      return to;
    };
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('panel-save')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    expect(
      File('$to.csv').readAsBytesSync(),
      utf8.encode('\u{feff}Buyer,Sacks\r\nThe baker,12\r\nThe clerk,7'),
    );
    expect(s.changed, isFalse);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('The clerk'), findsNothing);
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('pictures are saved each under a number of its own', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'pictures.pdf');
    final got = await call('palimpsest_extract', {
      'what': 'pictures',
      'page': 1,
    });
    await call('palimpsest_give', {
      'title': 'Two photographs',
      'pictures': [
        for (final p in (got['pictures'] as List).cast<Map>().take(2))
          {'page': p['page'], 'drawing': p['drawing']},
      ],
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('Two photographs'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('found-picture-1')), findsOneWidget);
    // One that is there already is left alone.
    File(p.join(tmp.path, 'photo 1.jpg')).writeAsStringSync('mine');
    shell.findingTarget = (_, _) async => p.join(tmp.path, 'photo.jpg');
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('panel-save')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    expect(File(p.join(tmp.path, 'photo 1.jpg')).readAsStringSync(), 'mine');
    expect(File(p.join(tmp.path, 'photo 2.jpg')).existsSync(), isTrue);
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('the page it is on says so, and can still be used', (
    tester,
  ) async {
    final (shell, bridge, call) = await desk(tester, 'journal.pdf');
    bridge.workLinger = const Duration(seconds: 2);
    await call('palimpsest_read', {'page': 1});
    await tester.pump();
    expect(find.byKey(const ValueKey('assistant-tag')), findsOneWidget);
    final marked = tester.widgetList<AgentTouched>(find.byType(AgentTouched));
    expect([for (final m in marked) m.active], contains(true));
    final s = shell.session!;
    s.tool = Tool.edit;
    await tester.pump(const Duration(milliseconds: 100));
    final b = s
        .modelNow(0)!
        .lines
        .firstWhere((l) => l.text.contains('green book'))
        .quad
        .bounds;
    await tester.tapAt(Desk(tester, shell).at(0, b.left + 20, b.top + 4));
    await tester.pump(const Duration(milliseconds: 400));
    expect(s.typing ?? s.picked, isNotNull);
    bridge.workLinger = Duration.zero;
    await closeShell(tester);
    bridge.dispose();
  });

  testWidgets('another file starts afresh', (tester) async {
    final (shell, bridge, call) = await desk(tester, 'tables.pdf');
    await call('palimpsest_give', {'title': 'In short', 'text': 'A word.'});
    await tester.pumpAndSettle();
    await tester.tap(find.text('In short'));
    await tester.pumpAndSettle();
    expect(find.text('A word.'), findsOneWidget);
    await call('palimpsest_open', {'path': copyOf(tmp, 'journal.pdf')});
    await tester.pumpAndSettle();
    expect(find.text('A word.'), findsNothing);
    expect(shell.session!.findings, isEmpty);
    await closeShell(tester);
    bridge.dispose();
  });
}
