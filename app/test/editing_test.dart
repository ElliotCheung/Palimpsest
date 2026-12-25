import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/dialogs.dart';
import 'package:palimpsest/ui/keys.dart';
import 'package:palimpsest/ui/pointers.dart';

import 'support.dart';

/// Blocks and words with the one tool there is for both.
void main() {
  late Directory tmp;
  setUpAll(() => tmp = Directory.systemTemp.createTempSync('palimpsest_edit'));
  tearDownAll(() => tmp.deleteSync(recursive: true));

  Future<Desk> open(WidgetTester tester, String file, {int page = 0}) =>
      openDesk(tester, copyOf(tmp, file), Tool.edit, page: page);

  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  /// Lets the arrow keys settle into their step.
  Future<void> nudged(Desk desk) async {
    await desk.tester.pump(const Duration(milliseconds: 700));
    await desk.settle();
  }

  group('blocks', () {
    testWidgets('are framed under the pointer, and taken by the grip', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final line = await desk.line(1, 'The boats had names');
      final box = PickedBlock.of(await desk.session.model(1), line).box;
      final was = await desk.everything();
      // The grip stands beside the upper left corner of the frame.
      final grip = desk.at(1, box.left, box.top) + const Offset(-6 - 10, 6);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.moveTo(grip);
      await tester.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        Pointers.movable,
      );
      await mouse.down(grip);
      await mouse.moveBy(Offset(10, 60) * desk.zoom);
      await mouse.moveBy(Offset(11, 63) * desk.zoom);
      await mouse.up();
      await desk.settle();
      expect(desk.steps, ['Moved text on page 2']);
      expect(desk.picked.lines.length, 8);
      final now = desk.picked.box;
      expect(now.top - box.top, closeTo(123, 6));
      // Nothing else went with it.
      final all = await desk.everything();
      expect(was.where((l) => !all.contains(l)).length, 8);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('line up with what else stands on the page', (tester) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final session = desk.session;
      await desk.pickLine(1, 'The boats had names');
      final box = desk.picked.box;
      // Out by 20, then back to within a point and a half of the margin.
      await desk.drag(
        desk.at(1, (box.left + box.right) / 2, box.top + 4),
        20,
        0,
      );
      expect(desk.picked.box.left, closeTo(box.left + 20, 0.6));
      final out = desk.picked.box;
      await desk.drag(
        desk.at(1, (out.left + out.right) / 2, out.top + 4),
        -18.5,
        0,
      );
      // As close as the letters' own edges are to one another.
      expect(desk.picked.box.left, closeTo(box.left, 0.5));
      expect(session.stepsStanding, 2);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('go with the arrow keys, all of it one step, and stay on the '
        'paper', (tester) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.pickLine(1, 'The boats had names');
      final box = desk.picked.box;
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump(const Duration(milliseconds: 40));
      }
      await nudged(desk);
      expect(desk.steps, ['Moved text on page 2']);
      expect(desk.picked.box.left, closeTo(box.left + 5, 0.1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      for (var i = 0; i < 90; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await nudged(desk);
      expect(desk.picked.box.top, closeTo(0, 0.5));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('are sized with Alt and the arrow keys', (tester) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.pickLine(1, 'The boats had names');
      final was = desk.picked.para!;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      for (var i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await nudged(desk);
      final now = desk.picked.para!;
      expect(now.text, was.text);
      expect(
        now.parts.single.box.right,
        closeTo(was.parts.single.box.right - 40, 0.6),
      );
      expect(desk.steps, ['Resized a paragraph on page 2']);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('several are picked by going round them, or one by one', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final session = desk.session;
      final model = await session.model(1);
      final a = PickedBlock.of(
        model,
        await desk.line(1, 'The river is not a large one'),
      );
      final b = PickedBlock.of(model, await desk.line(1, 'The boats had'));
      // From the white beside the upper one into the lower one.
      final from = desk.at(1, a.box.left - 40, a.box.top + 4);
      final to = desk.at(1, b.box.left + 30, b.box.top + 20);
      await tester.dragFrom(from, to - from, kind: PointerDeviceKind.mouse);
      await desk.settle();
      final both = session.picked! as PickedSeveral;
      expect(both.things, 2);
      expect(both.lines.length, a.lines.length + b.lines.length);
      expect(find.text('2 things on page 2'), findsOneWidget);
      // Moved together, as one step, and still picked.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await nudged(desk);
      expect(desk.steps, ['Moved text on page 2']);
      expect((session.picked! as PickedSeveral).things, 2);
      // Shift and a click lets one of them go again.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      final box = (await desk.line(1, 'The boats had')).quad.bounds;
      await desk.click(1, box.left + 60, (box.top + box.bottom) / 2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(desk.picked.lines.first.text, a.lines.first.text);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await desk.settle();
      expect(session.picked, isNull);
      expect(desk.steps.last, 'Removed text on page 2');
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Enter goes on to type in the one that is picked', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.pickLine(1, 'The boats had names');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await desk.settle();
      expect(desk.typing.original, startsWith('The boats had names'));
      expect(desk.hasKeys, isTrue);
      await closeShell(tester);
    }, variant: windows);
  });

  group('typing', () {
    testWidgets('Enter at the end starts a paragraph with the next letter', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.clickLine(1, 'The river is not a large one');
      final text = desk.typing.original, end = text.length;
      final next = await desk.line(1, 'The boats had names');
      desk.session.moveCaret(end, end);
      await desk.settle();
      final above = desk.session.caret!.$2.$2;
      await desk.press(LogicalKeyboardKey.enter);
      // Nothing is on the page yet; the caret stands where it will start.
      expect(desk.typing.breaks, isTrue);
      expect(desk.session.changed, isFalse);
      expect(desk.session.caret!.$2.$2, greaterThan(above + 8));
      await desk.type('Mills came later.');
      expect(desk.typing.want, 'Mills came later.');
      expect(desk.typing.original, startsWith('M'));
      await desk.press(LogicalKeyboardKey.enter, control: true);
      final model = await desk.session.model(1);
      final para = model.paraOf(await desk.line(1, 'Mills came later.'))!;
      expect(para.text, 'Mills came later.');
      expect(
        model.paras.map((p) => p.text),
        contains(text),
        reason: 'the one before reads as it did',
      );
      // What stood under it made room.
      final now = await desk.line(1, 'The boats had names');
      expect(now.quad.bounds.top, greaterThan(next.quad.bounds.top + 8));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Backspace after such an Enter goes back to the paragraph', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.clickLine(1, 'The river is not a large one');
      final text = desk.typing.original, end = text.length;
      desk.session.moveCaret(end, end);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.enter);
      await desk.press(LogicalKeyboardKey.backspace);
      expect(desk.typing.breaks, isFalse);
      expect(desk.typing.want, text);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('the arrows lead from one paragraph into the next', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.clickLine(1, 'The river is not a large one');
      final river = desk.typing.original;
      desk.session.moveCaret(river.length, river.length);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.arrowRight);
      expect(desk.typing.original, startsWith('The boats had names'));
      expect(desk.typing.extent, 0);
      await desk.press(LogicalKeyboardKey.arrowUp);
      expect(desk.typing.original, river);
      expect(desk.hasKeys, isTrue);
      expect(desk.session.changed, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Tab does not end it, and saving does not either', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      await desk.clickLine(1, 'The boats had names');
      await desk.caretBefore('had names');
      await desk.press(LogicalKeyboardKey.tab);
      expect(desk.session.typing, isNotNull);
      await desk.type('all ');
      final at = desk.typing.extent;
      await desk.press(LogicalKeyboardKey.keyS, command: true);
      await desk.settle();
      expect(desk.session.changed, isFalse);
      expect(desk.typing.want, startsWith('The boats all had names'));
      expect(desk.typing.extent, at);
      expect(desk.hasKeys, isTrue);
      await desk.type('so ');
      expect(desk.typing.want, startsWith('The boats all so had names'));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what an input method puts together waits beside the caret', (
      tester,
    ) async {
      final desk = await open(tester, 'xelatex-cjk.pdf');
      final para = (await desk.session.model(
        0,
      )).paras.firstWhere((p) => p.text.contains('随钻电磁测井仪器'));
      final line = (await desk.session.model(0)).lines[para.lines.first];
      final b = line.quad.bounds;
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      final text = desk.typing.want;
      desk.session.moveCaret(4, 4);
      await desk.settle();
      void put(String letters, {required bool composing}) =>
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: text.replaceRange(4, 4, letters),
              selection: TextSelection.collapsed(offset: 4 + letters.length),
              composing: composing
                  ? TextRange(start: 4, end: 4 + letters.length)
                  : TextRange.empty,
            ),
          );
      put('zu', composing: true);
      await desk.settle();
      put("zuan'jing", composing: true);
      await desk.settle();
      expect(find.text("zuan'jing"), findsOneWidget);
      expect(desk.typing.want, text);
      expect(desk.session.changed, isFalse);
      put('钻井', composing: false);
      await desk.settle();
      expect(find.byKey(const ValueKey('typing-pending')), findsNothing);
      expect(desk.typing.want, text.replaceRange(4, 4, '钻井'));
      expect(desk.steps, ['Changed text on page 1']);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Chinese goes back letter by letter', (tester) async {
      final desk = await open(tester, 'xelatex-cjk.pdf');
      final para = (await desk.session.model(
        0,
      )).paras.firstWhere((p) => p.text.contains('随钻电磁测井仪器'));
      final line = (await desk.session.model(0)).lines[para.lines.first];
      final b = line.quad.bounds;
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      final text = desk.typing.want;
      desk.session.moveCaret(4, 4);
      await desk.settle();
      await desk.type('钻井');
      // The field's own undo goes by the platform the test is set to.
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      expect(desk.typing.want, text.replaceRange(4, 4, '钻'));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('the controls say what is selected, and Ctrl B turns it bold '
        'and back', (tester) async {
      final desk = await open(tester, 'latex.pdf');
      await desk.clickLine(0, 'Logging');
      // In a family that is on this computer in both faces.
      final fonts = await DirectEngine().call('fontList');
      final family = [
        for (final f in (fonts['families'] as List).cast<Map>())
          if (const {
                'Times New Roman',
                'Liberation Serif',
                'DejaVu Serif',
                'Times',
              }.contains(f['family']) &&
              (f['faces'] as List).map((face) => '$face').toSet().containsAll(
                const ['upright', 'bold'],
              ))
            f['family'] as String,
      ].firstOrNull;
      if (family == null) {
        markTestSkipped('No well-known family with a bold face is here.');
        return;
      }
      await desk.session.restyle(font: family);
      await desk.settle();
      final word = desk.typing.want.indexOf('borehole');
      desk.session.moveCaret(word, word + 8);
      await desk.settle();
      expect(desk.session.typedStyle.bold, isFalse);
      final sidebar = find.byKey(const ValueKey('side-search'));
      expect(sidebar, findsOneWidget);
      await desk.press(LogicalKeyboardKey.keyB, command: true);
      await desk.moment();
      expect(desk.session.typedStyle.bold, isTrue);
      expect(sidebar, findsOneWidget, reason: 'the sidebar stays');
      expect(
        tester
            .widget<ToggleButton>(find.byKey(const ValueKey('typing-bold')))
            .checked,
        isTrue,
      );
      // All of the paragraph is in more than one now.
      desk.session.moveCaret(0, 0);
      await desk.settle();
      expect(desk.session.typedStyle.bold, isNull);
      expect(find.text('Several fonts'), findsOneWidget);
      desk.session.moveCaret(word, word + 8);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.keyB, command: true);
      await desk.moment();
      expect(desk.session.typedStyle.bold, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a third click takes all of the paragraph', (tester) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final b = (await desk.line(1, 'The boats had names')).quad.bounds;
      final at = desk.at(1, b.left + 20, (b.top + b.bottom) / 2);
      Future<void> tap() async {
        await tester.tapAt(at, kind: PointerDeviceKind.mouse);
        await desk.settle();
      }

      await tap();
      await tap();
      final t = desk.typing;
      expect(t.want.substring(t.from, t.to), isNot(contains(' ')));
      expect(t.to - t.from, greaterThan(1));
      await tap();
      expect((t.from, t.to), (0, t.want.length));
      await closeShell(tester);
    }, variant: windows);
  });

  group('links', () {
    testWidgets('are put on what is selected, changed, and taken off', (
      tester,
    ) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final session = desk.session;
      await desk.clickLine(1, 'The boats had names');
      final at = desk.typing.want.indexOf('names');
      session.moveCaret(at, at + 5);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.keyK, command: true);
      expect(find.text('Add a link'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('link-address')),
        'example.com/boats',
      );
      await tester.pump();
      await desk.tap('link-ok');
      await desk.moment();
      expect(desk.steps, ['Added a link on page 2']);
      // The typing goes on, with the caret in the link.
      expect(desk.hasKeys, isTrue);
      final (page, link) = session.typedLink!;
      expect((page, link.uri), (1, 'https://example.com/boats'));
      expect(
        find.textContaining('Links to https://example.com/boats'),
        findsOneWidget,
      );
      // It goes with its words, also while these are typed.
      session.moveCaret(at, at);
      await desk.settle();
      await desk.type('fine ');
      await session.extras(1);
      await desk.settle();
      expect(
        session.linksNow(1).firstWhere((l) => l.uri == link.uri).box.left,
        greaterThan(link.box.left + 8),
      );
      session.moveCaret(at + 7, at + 7);
      await desk.settle();
      // Changed to a page of the file, then taken off.
      await desk.press(LogicalKeyboardKey.keyK, command: true);
      expect(find.text('Change the link'), findsOneWidget);
      await desk.tap('link-to-true');
      await tester.enterText(find.byKey(const ValueKey('link-page')), '3');
      await tester.pump();
      await desk.tap('link-ok');
      await desk.moment();
      expect(session.typedLink!.$2.page, 2);
      await desk.press(LogicalKeyboardKey.keyK, command: true);
      await desk.tap('link-take-off');
      await desk.moment();
      expect(session.typedLink, isNull);
      expect(desk.typing.want, contains('The boats had fine names'));
      expect(desk.steps.last, 'Removed a link on page 2');
      await closeShell(tester);
    }, variant: windows);

    testWidgets('lead to the line that is pointed at', (tester) async {
      final desk = await open(tester, 'pages.pdf', page: 1);
      final session = desk.session;
      await desk.pickLine(1, 'The boats had names');
      await desk.tap('picked-link');
      await desk.tap('link-to-true');
      await desk.tap('link-point');
      expect(session.placing, isA<PlacingAim>());
      expect(find.text('Where the link leads'), findsOneWidget);
      session.goTo(2);
      await desk.settle();
      final there = (await session.model(2)).lines[3];
      final b = there.quad.bounds;
      await desk.click(2, b.left + 20, (b.top + b.bottom) / 2);
      expect(session.placing, isNull);
      await session.extras(1);
      final link = session.linksNow(1).firstWhere((l) => l.page == 2);
      expect(link.y, closeTo(b.top - 2, 1));
      expect(link.boxes, hasLength(8));
      expect(desk.steps, ['Added a link on page 2']);
      await closeShell(tester);
    }, variant: windows);

    test('an address is one that can be led to', () {
      expect(linkAddress('example.com'), 'https://example.com');
      expect(linkAddress(' http://a.org/x '), 'http://a.org/x');
      expect(linkAddress('me@example.com'), 'mailto:me@example.com');
      for (final no in [
        '',
        'two words',
        'javascript:alert(1)',
        'word',
        'https://',
      ]) {
        expect(linkAddress(no), isNull, reason: no);
      }
    });
  });

  group('linked blocks', () {
    const words =
        'The quick brown fox jumps over the lazy dog while seven wizards '
        'quietly fix the broken lamps of an old harbour town before winter.';

    Future<Desk> withBlock(WidgetTester tester) async {
      final desk = await open(tester, 'widths.pdf');
      await desk.session.addText(0, words, x: 60, y: 260, width: 170, size: 11);
      await desk.settle();
      return desk;
    }

    /// What the lines of the block that is in hand say.
    String said(Desk desk) =>
        [for (final l in desk.picked.lines) l.text].join(' ');

    testWidgets('a new one takes the last lines, and the words run on', (
      tester,
    ) async {
      final desk = await withBlock(tester);
      final session = desk.session;
      await desk.pickLine(0, 'The quick');
      expect(desk.picked.lines, hasLength(4));
      await desk.tap('block-run-on');
      await desk.tap('run-on');
      expect(session.placing, isA<PlacingBlock>());
      expect(find.text('Where the text continues'), findsOneWidget);
      // Two lines high, and wider.
      await desk.drag(desk.at(0, 300, 420), 220, 26);
      expect(session.placing, isNull);
      expect(desk.steps.last, 'Let a text run on in another block on page 1');
      final para = desk.picked.para!;
      expect(para.text, words);
      expect([for (final p in para.parts) p.linked], [false, true]);
      expect(desk.picked.part, 1);
      expect(desk.picked.box.left, closeTo(300, 0.5));
      expect(said(desk), startsWith('fix the broken'));

      // Typing in the first moves words into the second, and the first stays
      // as high as it was.
      final first = para.parts.first.box;
      await desk.clickLine(0, 'The quick');
      final at = desk.typing.want.indexOf('quick');
      session.moveCaret(at, at);
      await desk.settle();
      await desk.type('remarkably agile and very ');
      expect(desk.typing.want, contains('very quick brown'));
      final now = desk.typing.para;
      expect(now.lines.length, 4);
      expect(now.parts.first.box.bottom, closeTo(first.bottom, 0.5));
      await desk.press(LogicalKeyboardKey.enter, command: true);
      await desk.moment();
      await desk.pickLine(0, 'The remarkably');
      expect(desk.picked.lines, hasLength(2));
      expect(
        desk.picked.para!.parts.first.box.bottom,
        closeTo(first.bottom, 1),
      );

      // From one to the other, and two texts again.
      await desk.tap('block-run-on');
      await desk.tap('run-on-show');
      expect(desk.picked.part, 1);
      await desk.tap('block-run-on');
      await desk.tap('run-from-part');
      await desk.moment();
      expect(desk.steps.last, 'Parted two linked blocks on page 1');
      expect(desk.picked.para!.parts, hasLength(1));
      expect(desk.picked.box.left, closeTo(300, 0.5));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('one that stands there is clicked, and each keeps its shape', (
      tester,
    ) async {
      final desk = await withBlock(tester);
      final session = desk.session;
      await session.addText(
        0,
        'Meanwhile the baker opens early and sells warm bread.',
        x: 320,
        y: 300,
        width: 130,
        size: 11,
      );
      await desk.settle();
      await desk.pickLine(0, 'The quick');
      await desk.tap('block-run-on');
      await desk.tap('run-on');
      final other = (await desk.line(0, 'Meanwhile')).quad.bounds;
      await desk.click(0, other.left + 20, (other.top + other.bottom) / 2);
      expect(desk.picked.para!.parts, hasLength(2));
      expect(desk.picked.para!.text, contains('winter. Meanwhile'));
      expect(said(desk), startsWith('Meanwhile the baker'));
      // The first made less high gives its last lines to the second.
      await desk.pickLine(0, 'The quick');
      final para = desk.picked.para!;
      final box = para.parts.first.box, second = para.parts.last.box;
      session
        ..startShaping(para, 0)
        ..shapeTo(bottom: box.bottom - 28);
      await session.endShaping();
      await desk.settle();
      final after = desk.picked.para!;
      expect(after.parts.first.box.width, closeTo(box.width, 0.5));
      expect(after.parts.last.box.width, closeTo(second.width, 0.5));
      expect(after.parts.last.box.top, closeTo(second.top, 0.5));
      expect(after.parts.last.from, 2);
      expect(after.text, para.text);
      // The one in hand moves by itself.
      expect(desk.picked.lines, hasLength(2));
      await session.movePicked(desk.picked, 0, 100);
      await desk.settle();
      final moved = (await session.paragraph(0, desk.picked.lines.first.line));
      expect(moved.parts.first.box.top, closeTo(box.top + 100, 0.5));
      expect(moved.parts.last.box.top, closeTo(second.top, 0.5));
      await closeShell(tester);
    }, variant: windows);
  });

  testWidgets('the zoom buttons keep the place', (tester) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'pages.pdf'));
    final session = sessionOf(shell);
    session.goTo(2, y: 300);
    await tester.pumpAndSettle();
    final page = find.byKey(const ValueKey('page-2'));
    final view = tester.getRect(find.byKey(const ValueKey('pages')));
    double middle() {
      final sheet = tester.getRect(page);
      return (view.center.dy - sheet.top) / sheet.height;
    }

    final was = middle();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Larger (${keyName('Ctrl +')})'));
      await tester.pumpAndSettle();
      expect(session.page, 2);
      expect(middle(), closeTo(was, 0.01));
    }
    await closeShell(tester);
  });
}
