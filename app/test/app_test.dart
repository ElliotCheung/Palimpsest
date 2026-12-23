// The window on real files, with the real engine (GALLEY_NATIVE names the
// library when it is not beside the tests).
import 'dart:convert';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:galley/agent/bridge.dart';
import 'package:galley/app_settings.dart';
import 'package:galley/session.dart';
import 'package:galley_core/galley_core.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('galley_app_test'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  testWidgets('the start page offers to open a PDF', (tester) async {
    await openShell(tester);
    expect(find.text('Which file today?'), findsOneWidget);
    expect(find.text('Choose a PDF'), findsOneWidget);
    expect(find.text('Open a PDF'), findsOneWidget);
    expect(
      find.text('The files you open will be listed here.'),
      findsOneWidget,
    );
    await closeShell(tester);
  });

  testWidgets('a file that is not a PDF is said to be none', (tester) async {
    await openShell(tester, file: data('red.png'));
    expect(find.text('red.png is not a PDF'), findsOneWidget);
    await closeShell(tester);
  });

  testWidgets('opens a file and shows its pages', (tester) async {
    final shell = await openShell(tester, file: data('book.pdf'));
    final session = sessionOf(shell);
    expect(session.pageCount, 3);
    expect(find.byKey(const ValueKey('page-0')), findsOneWidget);
    expect(find.textContaining('page 1 of 3'), findsOneWidget);
    // The sidebar lists the pages, and its own contents.
    expect(find.byKey(const ValueKey('thumb-0')), findsOneWidget);
    await tester.tap(find.text('Contents'));
    await tester.pumpAndSettle();
    expect(find.text('Chapter 2'), findsOneWidget);
    await tester.tap(find.text('Chapter 2'));
    await tester.pumpAndSettle();
    expect(session.page, 1);
    await closeShell(tester);
  });

  testWidgets('a locked file opens once its password is typed', (tester) async {
    final shell = await openShell(tester, file: data('enc-user.pdf'));
    final session = sessionOf(shell);
    expect(session.locked, isTrue);
    expect(find.text('This file is locked'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('locked-password')),
      'not it',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('locked-open')));
    await tester.pumpAndSettle();
    expect(session.locked, isTrue);
    expect(find.textContaining('does not open this file'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('locked-password')),
      'open sesame',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('locked-open')));
    await tester.pumpAndSettle();
    expect(session.locked, isFalse);
    expect(find.byKey(const ValueKey('page-0')), findsOneWidget);
    // Its owner did not allow changes: editing says so, and offers the way.
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('notice-restricted')), findsOneWidget);
    await closeShell(tester);
  });

  testWidgets('a line is changed where it stands, and undone', (tester) async {
    final file = copyOf(tmp, 'writer.pdf');
    final shell = await openShell(tester, file: file);
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final line = model.lines.firstWhere(
      (l) => l.text.contains('second quarter'),
    );
    final before = [for (final l in model.lines) l.quad.bounds.top];
    // A click on the line picks it; its text is there to change.
    final sheet = tester.getTopLeft(find.byKey(const ValueKey('page-0')));
    final zoom =
        tester.getSize(find.byKey(const ValueKey('page-0'))).width /
        session.info.sizes[0].$1;
    final box = line.quad.bounds;
    await tester.tapAt(
      sheet +
          Offset(
            (box.left + box.right) / 2 * zoom,
            (box.top + box.bottom) / 2 * zoom,
          ),
    );
    await tester.pumpAndSettle();
    expect(session.picked, isA<PickedLine>());
    expect(find.byKey(const ValueKey('line-text')), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('line-text')),
      line.text.replaceFirst('second quarter', 'third quarter'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('line-apply')));
    await tester.pumpAndSettle();
    expect(session.changed, isTrue);
    final after = await session.model(0);
    expect(after.lines[line.line].text, contains('third quarter'));
    expect([for (final l in after.lines) l.quad.bounds.top], before);
    expect(session.lastStep?.words, 'Changed text on page 1');
    // Undo, from the bar.
    await tester.tap(find.byKey(const ValueKey('bar-undo')));
    await tester.pumpAndSettle();
    expect((await session.model(0)).lines[line.line].text, line.text);
    expect(session.changed, isFalse);
    await closeShell(tester);
  });

  testWidgets('Save writes the change to the file', (tester) async {
    final file = copyOf(tmp, 'writer.pdf');
    final shell = await openShell(tester, file: file);
    final session = sessionOf(shell);
    final model = await session.model(0);
    final line = model.lines.firstWhere(
      (l) => l.text.contains('second quarter'),
    );
    await session.editLine(
      0,
      line.line,
      line.text.replaceFirst('second quarter', 'third quarter'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bar-save')));
    await tester.pumpAndSettle();
    expect(session.changed, isFalse);
    final native = GalleyNative.load();
    final again = native.call('open', {'path': file});
    final text =
        native.call('text', {'doc': again['doc'], 'page': 0})['text'] as String;
    native.call('close', {'doc': again['doc']});
    expect(text, contains('third quarter'));
    await closeShell(tester);
  });

  testWidgets('words are found, and counted', (tester) async {
    final shell = await openShell(tester, file: data('book.pdf'));
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('bar-find')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('find-field')), 'chapter');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(session.hits.length, greaterThanOrEqualTo(3));
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('find-count'))).data,
      startsWith('1 of '),
    );
    session.nextHit();
    await tester.pumpAndSettle();
    expect(session.hitAt, 1);
    await closeShell(tester);
  });

  testWidgets('a form field is filled in from the panel', (tester) async {
    final file = copyOf(tmp, 'form.pdf');
    final shell = await openShell(tester, file: file);
    final session = sessionOf(shell);
    await session.extras(0);
    await tester.pumpAndSettle();
    final field = session.fieldsNow(0).firstWhere((f) => f.type == 'text');
    final sheet = tester.getTopLeft(find.byKey(const ValueKey('page-0')));
    final zoom =
        tester.getSize(find.byKey(const ValueKey('page-0'))).width /
        session.info.sizes[0].$1;
    await tester.tapAt(
      sheet +
          Offset(
            (field.box.left + field.box.right) / 2 * zoom,
            (field.box.top + field.box.bottom) / 2 * zoom,
          ),
    );
    await tester.pumpAndSettle();
    expect(session.picked, isA<PickedField>());
    await tester.enterText(find.byKey(const ValueKey('field-text')), 'Ada');
    await tester.tap(find.byKey(const ValueKey('field-apply')));
    await tester.pumpAndSettle();
    expect(
      session.fieldsNow(0).firstWhere((f) => f.widget == field.widget).value,
      'Ada',
    );
    expect(session.lastStep?.what, 'Filled in a field');
    await closeShell(tester);
  });

  testWidgets('text is selected by dragging, and copied', (tester) async {
    final shell = await openShell(tester, file: data('book.pdf'));
    final session = sessionOf(shell);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final page = find.byKey(const ValueKey('page-0'));
    final zoom = tester.getSize(page).width / session.info.sizes[0].$1;
    final origin = tester.getTopLeft(page);
    await tester.dragFrom(
      origin + Offset(74 * zoom, 116 * zoom),
      Offset(200 * zoom, 6 * zoom),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    final picked = session.picked;
    expect(picked, isA<PickedText>());
    expect((picked as PickedText).text, contains('quick brown'));
    await tester.tap(find.byKey(const ValueKey('selection-copy')));
    await tester.pumpAndSettle();
    expect(copied.single, picked.text);
    await closeShell(tester);
  });

  testWidgets('a picture is picked, dragged and removed', (tester) async {
    final file = copyOf(tmp, 'book.pdf');
    final shell = await openShell(tester, file: file);
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final picture = model.drawings.firstWhere((d) => d.isImage);
    final was = picture.quad.bounds;
    final page = find.byKey(const ValueKey('page-0'));
    final zoom = tester.getSize(page).width / session.info.sizes[0].$1;
    final centre =
        tester.getTopLeft(page) +
        Offset(
          (was.left + was.right) / 2 * zoom,
          (was.top + was.bottom) / 2 * zoom,
        );
    await tester.tapAt(centre);
    await tester.pumpAndSettle();
    expect(session.picked, isA<PickedDrawing>());
    expect(find.text('Picture on page 1'), findsOneWidget);
    // With a mouse: a finger on a touch screen scrolls the pages instead.
    await tester.dragFrom(
      centre,
      Offset(40 * zoom, 30 * zoom),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    final moved = (await session.model(
      0,
    )).drawings[picture.drawing].quad.bounds;
    expect(moved.left, closeTo(was.left + 40, 1.5));
    expect(moved.top, closeTo(was.top + 30, 1.5));
    expect(session.lastStep?.what, 'Moved a picture');
    await tester.tap(find.byKey(const ValueKey('drawing-remove')));
    await tester.pumpAndSettle();
    expect((await session.model(0)).drawings.length, model.drawings.length - 1);
    expect(session.stepsStanding, 2);
    await closeShell(tester);
  });

  testWidgets(
    'what an assistant suggests is accepted or dismissed in the window',
    (tester) async {
      final file = copyOf(tmp, 'writer.pdf');
      final settings = AppSettings.memory();
      final bridge = AgentBridge(
        settings,
        transport: NoPipe.new,
        tick: const Duration(hours: 1),
      )..start();
      final shell = await openShell(
        tester,
        file: file,
        settings: settings,
        bridge: bridge,
      );
      final session = sessionOf(shell);
      Future<Map<String, dynamic>> agent(String tool, Map<String, dynamic> a) =>
          bridge.handle(1, jsonEncode({'tool': tool, 'arguments': a}));
      await agent('galley_connect', {'client': 'Claude Code'});
      await tester.pumpAndSettle();
      expect(
        find.text('Claude Code asks to work on your PDFs'),
        findsOneWidget,
      );
      await tester.tap(find.text('Allow this time'));
      await tester.pumpAndSettle();
      await agent('galley_edit', {
        'changes': [
          {
            'op': 'replace',
            'args': {
              'page': 1,
              'find': 'second quarter',
              'replace': 'third quarter',
            },
            'reason': 'The report covers July to September.',
          },
          {
            'op': 'replace',
            'args': {'page': 1, 'find': 'booklets', 'replace': 'leaflets'},
          },
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('Changes (2)'), findsOneWidget);
      await tester.tap(find.text('Changes (2)'));
      await tester.pumpAndSettle();
      expect(find.text('The report covers July to September.'), findsOneWidget);
      expect(session.changed, isFalse);
      await tester.tap(find.byKey(const ValueKey('accept-s1')));
      await tester.pumpAndSettle();
      expect((await session.pageText(0))['text'], contains('third quarter'));
      expect(session.lastStep?.by, 'Claude Code');
      await tester.tap(find.byKey(const ValueKey('dismiss-s2')));
      await tester.pumpAndSettle();
      expect(session.waiting, isEmpty);
      expect((await session.pageText(0))['text'], contains('booklets'));
      expect(find.textContaining('suggested by Claude Code'), findsOneWidget);
      await closeShell(tester);
      bridge.dispose();
    },
  );

  testWidgets('closing a changed file asks first', (tester) async {
    final file = copyOf(tmp, 'writer.pdf');
    final shell = await openShell(tester, file: file);
    final session = sessionOf(shell);
    final model = await session.model(0);
    final line = model.lines.firstWhere((l) => l.editable);
    await session.editLine(0, line.line, '${line.text} x');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('side-close')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Save the changes to'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('leave-stay')));
    await tester.pumpAndSettle();
    expect(shell.session, isNotNull);
    await tester.tap(find.byKey(const ValueKey('side-close')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('leave-discard')));
    await tester.pumpAndSettle();
    expect(shell.session, isNull);
    expect(find.text('Which file today?'), findsOneWidget);
    await closeShell(tester);
  });
}
