// Adding text, pictures and a signature to a page, moving and sizing what is
// on it, and setting text in another font: the window on real files, with
// the real engine.
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/signature.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/look.dart' show AppKeys;

import 'support.dart';

void main() {
  late Directory tmp;
  setUpAll(
    () => tmp = Directory.systemTemp.createTempSync('palimpsest_add_test'),
  );
  tearDownAll(() => tmp.deleteSync(recursive: true));

  final page0 = find.byKey(const ValueKey('page-0'));

  /// Where a point of page 1 (in points) is on the screen.
  Offset at(WidgetTester tester, DocSession session, double x, double y) {
    final zoom = tester.getSize(page0).width / session.info.sizes[0].$1;
    return tester.getTopLeft(page0) + Offset(x * zoom, y * zoom);
  }

  Offset middle(WidgetTester tester, DocSession session, Box box) => at(
    tester,
    session,
    (box.left + box.right) / 2,
    (box.top + box.bottom) / 2,
  );

  /// The left edge of the frame of the block [line] stands in.
  Offset edge(
    WidgetTester tester,
    DocSession session,
    PageModel model,
    PageLine line,
  ) {
    final b = line.quad.bounds;
    return at(
          tester,
          session,
          PickedBlock.of(model, line).box.left,
          (b.top + b.bottom) / 2,
        ) -
        const Offset(6, 0);
  }

  /// Makes the pages small enough for all of page 1 to be in view.
  Future<void> wholePage(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byTooltip(AppKeys.name('Smaller (Ctrl −)')));
      await tester.pumpAndSettle();
    }
  }

  testWidgets('a paragraph is taken elsewhere by its edge, whole', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'latex.pdf'));
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final para = model.paras.firstWhere((p) => p.lines.length >= 3);
    final lines = [for (final i in para.lines) model.lines[i]];
    final others = [
      for (final l in model.lines)
        if (!para.lines.contains(l.line)) l.quad.bounds.top,
    ];
    // A click on its edge picks all of it.
    await tester.tapAt(edge(tester, session, model, lines[1]));
    await tester.pumpAndSettle();
    final picked = session.picked as PickedBlock;
    expect(picked.lines.map((l) => l.line), para.lines);
    expect(find.text('Paragraph on page 1'), findsOneWidget);

    // To the right and a little down: its lines keep their numbers.
    final zoom = tester.getSize(page0).width / session.info.sizes[0].$1;
    await tester.dragFrom(
      middle(tester, session, lines[1].quad.bounds),
      Offset(24 * zoom, 3 * zoom),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    var now = await session.model(0);
    for (final l in lines) {
      final was = l.quad.bounds, isNow = now.lines[l.line].quad.bounds;
      expect(isNow.left, closeTo(was.left + 24, 1.5));
      expect(isNow.top, closeTo(was.top + 3, 1.5));
      expect(now.lines[l.line].text, l.text);
    }
    // Nothing else on the page went with it.
    expect([
      for (final l in now.lines)
        if (!para.lines.contains(l.line)) l.quad.bounds.top,
    ], others);
    expect(session.lastStep?.words, 'Moved text on page 1');
    // It is still picked, and an arrow key moves it a point.
    expect(session.picked, isA<PickedBlock>());
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    now = await session.model(0);
    expect(
      now.lines[lines.first.line].quad.bounds.left,
      closeTo(lines.first.quad.bounds.left + 23, 0.2),
    );
    // Alt and a click on a line of it picks that line alone.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.tapAt(
      middle(tester, session, now.lines[lines[2].line].quad.bounds),
    );
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect((session.picked as PickedBlock).lines.single.line, lines[2].line);
    expect(find.text('Line on page 1'), findsOneWidget);
    // Two steps, each undone by itself.
    expect(session.stepsStanding, 2);
    await shell.session!.undo();
    await shell.session!.undo();
    await tester.pumpAndSettle();
    now = await session.model(0);
    expect(
      [for (final l in now.lines) l.quad.bounds.top],
      [for (final l in model.lines) l.quad.bounds.top],
    );
    await closeShell(tester);
  });

  testWidgets('typing at the foot of a column goes on in the next', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'journal.pdf'));
    final session = sessionOf(shell);
    await wholePage(tester);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final para = model.paras.firstWhere((p) => p.split > 0);
    expect(para.lines.length, 10);
    // A click in its last line of the left column: all of it is typed in.
    final foot = model.lines[para.lines[para.split - 1]];
    await tester.tapAt(middle(tester, session, foot.quad.bounds));
    await tester.pumpAndSettle();
    final typing = session.typing!;
    expect(typing.original, para.text);
    final cut = para.text.indexOf(' so that a reader');
    final want =
        '${para.text.substring(0, cut)} and year by year,${para.text.substring(cut)}';
    await tester.enterText(find.byKey(const ValueKey('page-typing')), want);
    await tester.pumpAndSettle();
    expect(session.typing, same(typing));
    final now = await session.model(0);
    final grown = now.paras.firstWhere((p) => p.split > 0);
    expect(grown.text, want);
    expect(grown.split, para.split);
    // The words that no longer fit the left column head the right one.
    final headOfNext = now.lines[grown.lines[grown.split]];
    expect(headOfNext.quad.bounds.left, closeTo(310, 0.5));
    expect(headOfNext.text, isNot(model.lines[para.lines[para.split]].text));
    expect(
      now.lines[grown.lines[grown.split - 1]].quad.bounds.right,
      closeTo(285, 0.5),
    );
    await tester.tap(find.byKey(const ValueKey('typing-done')));
    await tester.pumpAndSettle();
    expect(session.stepsStanding, 1);

    // The edge is that of the part in one column, not of both.
    await tester.tapAt(edge(tester, session, now, headOfNext));
    await tester.pumpAndSettle();
    final picked = session.picked as PickedBlock;
    expect(picked.lines.map((l) => l.line), grown.lines.sublist(grown.split));
    await closeShell(tester);
  });

  testWidgets('a right click on a picture saves it as the file holds it', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'writer.pdf'));
    final session = sessionOf(shell);
    await wholePage(tester);
    final model = await session.model(0);
    final picture = model.drawings.firstWhere((d) => d.isImage);
    // The dialog's answer: a name with no ending.
    final chosen = '${tmp.path}${Platform.pathSeparator}figure';
    String? suggested, format;
    shell.pictureTarget = (name, kind) async {
      suggested = name;
      format = kind;
      return chosen;
    };
    // On words there is no such menu.
    await tester.tapAt(
      middle(tester, session, model.lines.first.quad.bounds),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('picture-save')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    // On the picture there is, whichever tool is in use.
    expect(session.tool, Tool.read);
    await tester.tapAt(
      middle(tester, session, picture.quad.bounds),
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save the picture as…'));
    await tester.pumpAndSettle();
    expect(format, 'png');
    expect(suggested, endsWith('page 1 picture.png'));
    // The file has the ending of what it is, and the picture's own pixels.
    final file = File('$chosen.png');
    expect(file.existsSync(), isTrue);
    final bytes = file.readAsBytesSync();
    expect(bytes.sublist(1, 4), 'PNG'.codeUnits);
    expect(
      find.textContaining(
        'figure.png (${picture.width} × ${picture.height} pixels)',
      ),
      findsOneWidget,
    );
    // Nothing of the PDF was changed, and nothing is picked.
    expect(session.changed, isFalse);
    expect(session.picked, isNull);
    await closeShell(tester);
  });

  testWidgets('a picked picture is sized by a corner', (tester) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'book.pdf'));
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final picture = model.drawings.firstWhere((d) => d.isImage);
    final was = picture.quad.bounds;
    await tester.tapAt(middle(tester, session, was));
    await tester.pumpAndSettle();
    expect(session.picked, isA<PickedDrawing>());
    // Its lower right corner, pulled in: the upper left corner stays, and so
    // does its shape.
    final zoom = tester.getSize(page0).width / session.info.sizes[0].$1;
    await tester.dragFrom(
      at(tester, session, was.right, was.bottom),
      Offset(-was.width / 2 * zoom, -was.height / 2 * zoom),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    final now = (await session.model(0)).drawings[picture.drawing].quad.bounds;
    expect(now.left, closeTo(was.left, 0.5));
    expect(now.top, closeTo(was.top, 0.5));
    expect(now.width, closeTo(was.width / 2, 2));
    expect(now.height / now.width, closeTo(was.height / was.width, 0.02));
    expect(session.lastStep?.what, 'Resized a picture');
    await closeShell(tester);
  });

  testWidgets('new text goes where the click is, and is typed there', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'writer.pdf'));
    final session = sessionOf(shell);
    await wholePage(tester);
    final before = await session.model(0);
    await tester.tap(find.byKey(const ValueKey('bar-insert')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('insert-text')));
    await tester.pumpAndSettle();
    expect(session.placing, isA<PlacingText>());
    expect(find.byKey(const ValueKey('placing-bar')), findsOneWidget);
    // A place with nothing on it: beside the picture, under the table.
    const x = 300.0, y = 430.0;
    expect(before.lineAt(x + 20, y + 6), isNull);
    await tester.tapAt(at(tester, session, x, y));
    await tester.pumpAndSettle();
    final typing = session.typing!;
    expect(typing.fresh, isNotNull);
    expect(session.placing, isNull);
    // Nothing is on the page until something is typed.
    expect(session.changed, isFalse);
    final field = find.byKey(const ValueKey('page-typing'));
    await tester.enterText(field, 'Checked on site');
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Checked on site, 4 May');
    await tester.pumpAndSettle();
    expect(session.stepsStanding, 1);
    var now = await session.model(0);
    expect(now.lines.length, before.lines.length + 1);
    var added = now.lines.firstWhere((l) => l.text == 'Checked on site, 4 May');
    expect(added.quad.bounds.left, closeTo(x, 1.5));
    expect(added.quad.bounds.top, inInclusiveRange(y - 3, y + 6));
    // Larger, from the controls under the page: all of it, still one step.
    await session.restyle(size: 18);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(session.typing, same(typing));
    now = await session.model(0);
    added = now.lines.firstWhere((l) => l.text == 'Checked on site, 4 May');
    expect(added.size, closeTo(18, 0.1));
    expect(session.stepsStanding, 1);
    await tester.tap(find.byKey(const ValueKey('typing-done')));
    await tester.pumpAndSettle();
    expect(session.typing, isNull);
    expect(session.lastStep?.words, 'Added text on page 1');
    // The new line is text like any other: a paragraph that can be typed in.
    expect(added.editable, isTrue);
    await tester.tap(find.byKey(const ValueKey('bar-undo')));
    await tester.pumpAndSettle();
    expect((await session.model(0)).lines.length, before.lines.length);
    expect(session.changed, isFalse);
    await closeShell(tester);
  });

  testWidgets('new text is set to the width that is drawn out for it', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'writer.pdf'));
    final session = sessionOf(shell);
    await wholePage(tester);
    final before = await session.model(0);
    session.placing = const PlacingText();
    await tester.pumpAndSettle();
    // Beside the picture, where nothing stands.
    final zoom = tester.getSize(page0).width / session.info.sizes[0].$1;
    await tester.dragFrom(
      at(tester, session, 300, 420),
      Offset(160 * zoom, 30 * zoom),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(session.typing?.fresh?.width, closeTo(160, 2));
    await tester.enterText(
      find.byKey(const ValueKey('page-typing')),
      'The meter was read again on the fourth of May and the two figures agree.',
    );
    await tester.pumpAndSettle();
    final now = await session.model(0);
    final had = {for (final l in before.lines) l.text};
    final added = [
      for (final l in now.lines)
        if (!had.contains(l.text)) l,
    ];
    expect(now.lines.length, before.lines.length + added.length);
    expect(added.length, greaterThan(1));
    for (final l in added) {
      expect(l.quad.bounds.left, closeTo(300, 1.5));
      expect(l.quad.bounds.right, lessThan(300 + 160 + 1.5));
      expect(l.quad.bounds.top, greaterThan(415));
    }
    expect(
      added.map((l) => l.text).join(' '),
      'The meter was read again on the fourth of May and the two figures agree.',
    );
    await closeShell(tester);
  });

  testWidgets('a picture and a signature are put on a page', (tester) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'writer.pdf'));
    final session = sessionOf(shell);
    await wholePage(tester);
    final before = await session.model(0);
    session.placing = PlacingPicture(data('red.png'));
    await tester.pumpAndSettle();
    expect(find.text('A picture'), findsOneWidget);
    await tester.tapAt(at(tester, session, 300, 500));
    await tester.pumpAndSettle();
    var now = await session.model(0);
    expect(now.drawings.length, before.drawings.length + 1);
    final picture = (session.picked as PickedDrawing).drawing;
    expect(picture.isImage, isTrue);
    expect(picture.quad.bounds.left, closeTo(300, 0.5));
    expect(picture.quad.bounds.top, closeTo(500, 0.5));
    expect(session.lastStep?.words, 'Added a picture on page 1');
    // Once on the page it is moved like any other.
    expect(session.tool, Tool.edit);

    // A signature that was drawn: the file written for it goes once it is
    // on the page.
    final file = (await tester.runAsync(
      () => writeSignature([
        [const Offset(10, 40), const Offset(60, 10), const Offset(120, 44)],
        [const Offset(30, 60), const Offset(150, 56)],
      ]),
    ))!;
    expect(File(file).existsSync(), isTrue);
    session.placing = PlacingPicture(file, signature: true, temporary: true);
    await tester.pumpAndSettle();
    expect(find.text('Your signature'), findsOneWidget);
    await tester.tapAt(at(tester, session, 120, 640));
    await tester.pumpAndSettle();
    now = await session.model(0);
    expect(now.drawings.length, before.drawings.length + 2);
    final signature = (session.picked as PickedDrawing).drawing;
    expect(signature.quad.bounds.width, closeTo(150, 0.5));
    expect(session.lastStep?.words, 'Added a signature on page 1');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    expect(File(file).existsSync(), isFalse);
    // It is in the saved file too.
    await session.save();
    await tester.pumpAndSettle();
    expect(session.changed, isFalse);
    await closeShell(tester);
  });

  testWidgets('the signature is asked for before anything is placed', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'writer.pdf'));
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('bar-insert')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('insert-signature')));
    await tester.pumpAndSettle();
    expect(find.text('Your signature'), findsOneWidget);
    expect(find.textContaining('not a digital certificate'), findsOneWidget);
    // Nothing drawn yet: nothing to put on a page.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('signature-use')))
          .onPressed,
      isNull,
    );
    final pad = tester.getTopLeft(find.byKey(const ValueKey('signature-pad')));
    final pen = await tester.startGesture(
      pad + const Offset(40, 90),
      kind: PointerDeviceKind.mouse,
    );
    await pen.moveBy(const Offset(80, -40));
    await pen.moveBy(const Offset(80, 50));
    await pen.up();
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('signature-use')))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(session.placing, isNull);
    expect(session.changed, isFalse);
    await closeShell(tester);
  });

  testWidgets('what is selected of a paragraph is set in another size', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'latex.pdf'));
    final session = sessionOf(shell);
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final para = model.paras.firstWhere((p) => p.lines.length >= 3 && p.wraps);
    final first = model.lines[para.lines.first];
    await tester.tapAt(middle(tester, session, first.quad.bounds));
    await tester.pumpAndSettle();
    final typing = session.typing!;
    expect(find.byKey(const ValueKey('typing-font')), findsOneWidget);
    expect(find.byKey(const ValueKey('typing-bold')), findsOneWidget);
    // The second word of the paragraph, selected.
    final from = typing.original.indexOf(' ') + 1;
    final to = typing.original.indexOf(' ', from);
    final typed = tester
        .widget<EditableText>(find.byKey(const ValueKey('page-typing')))
        .controller;
    typed.selection = TextSelection(baseOffset: from, extentOffset: to);
    await tester.pump();
    expect((typing.from, typing.to), (from, to));
    // The size list, opened and chosen from: the typing waits meanwhile.
    await tester.tap(find.byKey(const ValueKey('typing-size')));
    await tester.pumpAndSettle();
    expect(session.typing, same(typing));
    await tester.tap(find.text('14 pt').last);
    await tester.pumpAndSettle();
    expect(session.lastStep?.words, 'Changed the font on page 1');
    // The paragraph reads as it did, and the typing goes on in it with the
    // same words selected.
    final again = session.typing!;
    expect(again, isNot(same(typing)));
    expect(again.original, typing.original);
    expect((again.from, again.to), (from, to));
    // The keys come back to the page a moment later.
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(session.typing, same(again));
    expect(
      tester
          .widget<EditableText>(find.byKey(const ValueKey('page-typing')))
          .focusNode
          .hasFocus,
      isTrue,
    );
    expect(again.held, isFalse);
    // Undone in one step.
    await tester.tap(find.byKey(const ValueKey('typing-done')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bar-undo')));
    await tester.pumpAndSettle();
    final back = await session.model(0);
    expect(
      [for (final l in back.lines) l.text],
      [for (final l in model.lines) l.text],
    );
    expect(session.changed, isFalse);
    await closeShell(tester);
  });
}
