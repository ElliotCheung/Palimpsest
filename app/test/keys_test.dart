/// The keys each system's programs have, and that a text field keeps its own.
/// docs/keys-and-pointers.md says where each comes from.
library;

import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/keys.dart';
import 'package:paper_clay/look.dart' show AppKeys;

import 'support.dart';

const _windows = TargetPlatform.windows,
    _linux = TargetPlatform.linux,
    _mac = TargetPlatform.macOS;

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('palimpsest-keys'));
  tearDown(() => tmp.deleteSync(recursive: true));

  ScrollPosition pages(WidgetTester tester) => tester
      .widget<ListView>(find.byKey(const ValueKey('pages')))
      .controller!
      .position;

  EditableText field(WidgetTester tester, String key) => tester.widget(
    find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(EditableText),
    ),
  );

  for (final system in systems) {
    final mac = system == _mac;

    group('going through the pages', () {
      testOn(system, 'keys alone turn them', (tester) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        final at = pages(tester);
        Future<void> press(LogicalKeyboardKey key, {bool shift = false}) =>
            pressKey(tester, key, shift: shift);
        expect(at.pixels, 0);
        // A button that was clicked does not keep them.
        await tester.tap(
          find.byKey(const ValueKey('tool-Tool.read')),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        await press(LogicalKeyboardKey.space);
        final screen = at.pixels;
        // Nearly all of a window, with a line of it left to read on from.
        expect(screen, inInclusiveRange(500, at.viewportDimension));
        await press(LogicalKeyboardKey.space, shift: true);
        expect(at.pixels, 0);
        await press(LogicalKeyboardKey.pageDown);
        expect(at.pixels, screen);
        await press(LogicalKeyboardKey.pageUp);
        expect(at.pixels, 0);
        await press(LogicalKeyboardKey.arrowDown);
        expect(at.pixels, inInclusiveRange(20, 80));
        await press(LogicalKeyboardKey.arrowUp);
        expect(at.pixels, 0);
        await press(LogicalKeyboardKey.end);
        expect(at.pixels, at.maxScrollExtent);
        await press(LogicalKeyboardKey.home);
        expect(at.pixels, 0);
        // The page is as wide as the window: there is nothing beside it.
        await press(LogicalKeyboardKey.arrowRight);
        expect(sessionOf(shell).page, 1);
        await press(LogicalKeyboardKey.arrowLeft);
        expect(sessionOf(shell).page, 0);
        await closeShell(tester);
      });

      testOn(system, 'a page at a time, and to both ends', (tester) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        final session = sessionOf(shell), at = pages(tester);
        await pressKey(tester, LogicalKeyboardKey.pageDown, command: true);
        expect(session.page, 1);
        await pressKey(tester, LogicalKeyboardKey.pageUp, command: true);
        expect(session.page, 0);
        if (mac) {
          await pressKey(tester, LogicalKeyboardKey.arrowDown, alt: true);
          expect(session.page, 1);
          await pressKey(tester, LogicalKeyboardKey.arrowUp, alt: true);
          expect(session.page, 0);
          await pressKey(tester, LogicalKeyboardKey.arrowDown, command: true);
          expect(at.pixels, at.maxScrollExtent);
          await pressKey(tester, LogicalKeyboardKey.arrowUp, command: true);
          expect(at.pixels, 0);
        } else {
          await pressKey(tester, LogicalKeyboardKey.end, command: true);
          expect(at.pixels, at.maxScrollExtent);
          await pressKey(tester, LogicalKeyboardKey.home, command: true);
          expect(at.pixels, 0);
        }
        await closeShell(tester);
      });

      testOn(system, 'back to where a link was clicked', (tester) async {
        final desk = await openDesk(tester, data('links.pdf'), Tool.read);
        double at() => pages(tester).pixels;
        Future<void> back() => mac
            ? pressKey(tester, LogicalKeyboardKey.bracketLeft, command: true)
            : pressKey(tester, LogicalKeyboardKey.arrowLeft, alt: true);
        Future<void> forth() => mac
            ? pressKey(tester, LogicalKeyboardKey.bracketRight, command: true)
            : pressKey(tester, LogicalKeyboardKey.arrowRight, alt: true);
        expect(at(), 0);
        await desk.click(0, 70, 133);
        final there = at();
        expect(there, greaterThan(200));
        await back();
        expect(at(), closeTo(0, 30));
        await forth();
        expect(at(), closeTo(there, 30));
        await back();
        // There is nothing before that.
        await back();
        expect(at(), closeTo(0, 30));
        await closeShell(tester);
      });

      testOn(system, 'a page by its number', (tester) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        Future<void> ask() async {
          switch (system) {
            case _mac:
              await pressKey(
                tester,
                LogicalKeyboardKey.keyG,
                command: true,
                alt: true,
              );
            case _linux:
              await pressKey(tester, LogicalKeyboardKey.keyL, command: true);
            default:
              await pressKey(
                tester,
                LogicalKeyboardKey.keyN,
                command: true,
                shift: true,
              );
          }
          expect(find.text('Go to page'), findsOneWidget);
        }

        Future<void> answer(String words) async {
          await tester.enterText(find.byType(EditableText).last, words);
          await tester.tap(find.text('Go'));
          await tester.pumpAndSettle();
        }

        await ask();
        await answer('4');
        expect(sessionOf(shell).page, 3);
        await ask();
        await answer('17');
        expect(sessionOf(shell).page, 3);
        expect(find.textContaining('There is no page “17”'), findsOneWidget);
        await closeShell(tester);
      });

      testOn(system, 'larger, smaller, and all of a page', (tester) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        double width() =>
            tester.getSize(find.byKey(const ValueKey('page-0'))).width;
        final was = width();
        // + is on a key of its own, or on that of = with Shift.
        await pressKey(tester, LogicalKeyboardKey.equal, command: true);
        final once = width();
        expect(once, greaterThan(was));
        await pressKey(
          tester,
          LogicalKeyboardKey.equal,
          command: true,
          shift: true,
        );
        expect(width(), greaterThan(once));
        await pressKey(tester, LogicalKeyboardKey.digit0, command: true);
        expect(width(), closeTo(was, 0.5));
        await pressKey(tester, LogicalKeyboardKey.digit1, command: true);
        expect(width(), closeTo(360 * 96 / 72, 0.5));
        sessionOf(shell).goTo(2);
        await tester.pumpAndSettle();
        await pressKey(tester, LogicalKeyboardKey.digit9, command: true);
        final sheet = tester.getRect(find.byKey(const ValueKey('page-2')));
        final view = tester.getRect(find.byKey(const ValueKey('pages')));
        expect(sheet.top, greaterThanOrEqualTo(view.top));
        expect(sheet.bottom, lessThanOrEqualTo(view.bottom));
        expect(sheet.height, greaterThan(view.height * 0.9));
        await closeShell(tester);
      });
    });

    group('the file and the window', () {
      testOn(system, 'one key closes the file, and then the window', (
        tester,
      ) async {
        final shell = await openShell(tester, file: data('book.pdf'));
        var quits = 0;
        shell.quit = () => quits++;
        await pressKey(tester, LogicalKeyboardKey.keyW, command: true);
        expect(shell.session, isNull);
        expect(quits, 0);
        await pressKey(tester, LogicalKeyboardKey.keyW, command: true);
        expect(quits, 1);
        await closeShell(tester);
      });

      testOn(system, 'the list of keys names those of the system', (
        tester,
      ) async {
        await openShell(tester, file: data('book.pdf'));
        for (final again in [false, true]) {
          again
              ? await pressKey(
                  tester,
                  LogicalKeyboardKey.slash,
                  command: true,
                  shift: true,
                )
              : await pressKey(tester, LogicalKeyboardKey.f1);
          expect(find.text('Keyboard shortcuts'), findsOneWidget);
          expect(find.text(mac ? '⌘W' : 'Ctrl W'), findsOneWidget);
          expect(find.textContaining(mac ? 'Ctrl' : '⌘'), findsNothing);
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
        }
        await closeShell(tester);
      });

      testOn(system, 'the keys are there once a locked file is open', (
        tester,
      ) async {
        final shell = await openShell(tester, file: data('enc-user.pdf'));
        await tester.enterText(
          find.byKey(const ValueKey('locked-password')),
          'open sesame',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('locked-open')));
        await tester.pumpAndSettle();
        expect(sessionOf(shell).locked, isFalse);
        await pressKey(tester, LogicalKeyboardKey.keyF, command: true);
        expect(find.byKey(const ValueKey('find-field')), findsOneWidget);
        await closeShell(tester);
      });
    });

    group('what is selected and picked', () {
      testOn(system, 'all the text of the file is selected and copied', (
        tester,
      ) async {
        final clip = Clip(tester);
        final desk = await openDesk(tester, data('book.pdf'), Tool.read);
        await pressKey(tester, LogicalKeyboardKey.keyA, command: true);
        final picked = desk.session.picked! as PickedText;
        expect(picked.page, 0);
        expect(picked.after.keys, [1, 2]);
        expect(find.textContaining('selected on 3 pages'), findsOneWidget);
        await pressKey(tester, LogicalKeyboardKey.keyC, command: true);
        expect(
          clip.copied,
          allOf(contains('Chapter 1'), contains('Chapter 3')),
        );
        await pressKey(
          tester,
          LogicalKeyboardKey.keyA,
          command: true,
          shift: true,
        );
        expect(desk.session.picked, isNull);
        await closeShell(tester);
      });

      testOn(system, 'while editing, all that stands on the page', (
        tester,
      ) async {
        final desk = await openDesk(tester, data('book.pdf'), Tool.edit);
        await pressKey(tester, LogicalKeyboardKey.keyA, command: true);
        final picked = desk.session.picked! as PickedSeveral;
        expect(picked.lines.length, greaterThanOrEqualTo(3));
        expect(picked.drawings, hasLength(1));
        await closeShell(tester);
      });

      testOn(system, 'a paragraph is copied, cut, and put down again', (
        tester,
      ) async {
        final clip = Clip(tester);
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        final session = desk.session;
        await desk.pickLine(0, 'The mill stands');
        await pressKey(tester, LogicalKeyboardKey.keyC, command: true);
        // As the paragraph reads: its lines are not broken.
        expect(
          clip.copied,
          startsWith(
            'The mill stands where the river bends, and it was there before',
          ),
        );
        expect(clip.copied, isNot(contains('\n')));
        clip.copied = null;
        await pressKey(tester, LogicalKeyboardKey.keyX, command: true);
        expect(clip.copied, startsWith('The mill stands'));
        expect(
          (await desk.everything()).where(
            (l) => l.$2.startsWith('The mill st'),
          ),
          isEmpty,
        );
        await pressKey(tester, LogicalKeyboardKey.keyV, command: true);
        expect(session.placing, isA<PlacingText>());
        expect(find.byKey(const ValueKey('placing-bar')), findsOneWidget);
        clip.copied = 'Put down here';
        await pressKey(tester, LogicalKeyboardKey.escape);
        await pressKey(tester, LogicalKeyboardKey.keyV, command: true);
        await desk.click(0, 60, 30);
        await desk.moment();
        expect(session.typing?.want, 'Put down here');
        expect(
          (await desk.everything()).map((l) => l.$2),
          contains('Put down here'),
        );
        await closeShell(tester);
      });

      testOn(system, 'both keys that delete remove what is picked', (
        tester,
      ) async {
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        for (final (key, words) in [
          (LogicalKeyboardKey.delete, 'The mill stands'),
          (LogicalKeyboardKey.backspace, 'In those days'),
        ]) {
          await desk.pickLine(0, words);
          await pressKey(tester, key);
          expect(
            (await desk.everything()).where((l) => l.$2.startsWith(words)),
            isEmpty,
            reason: words,
          );
        }
        await closeShell(tester);
      });

      testOn(system, 'arrows move what is picked, and not the pages', (
        tester,
      ) async {
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        await desk.pickLine(0, 'The mill stands');
        final at = pages(tester).pixels;
        final was = desk.picked.box;
        for (var i = 0; i < 3; i++) {
          await pressKey(tester, LogicalKeyboardKey.arrowDown);
        }
        await tester.pump(const Duration(milliseconds: 500));
        await desk.settle();
        expect(desk.picked.box.top, closeTo(was.top + 3, 0.1));
        expect(pages(tester).pixels, at);
        await closeShell(tester);
      });

      testOn(system, 'Escape puts back what is dragged', (tester) async {
        final desk = await openDesk(tester, copyOf(tmp, 'book.pdf'), Tool.edit);
        final was = await desk.everything();
        final box = PickedBlock.of(
          await desk.session.model(0),
          await desk.line(0, 'The quick'),
        ).box;
        final hand = await tester.startGesture(
          desk.at(0, box.left, box.top + 4) - const Offset(6, 0),
          kind: PointerDeviceKind.mouse,
        );
        await hand.moveBy(const Offset(30, 30));
        await hand.moveBy(const Offset(60, 60));
        await tester.pump();
        expect(desk.session.stopDrag, isNotNull);
        await pressKey(tester, LogicalKeyboardKey.escape);
        expect(desk.session.stopDrag, isNull);
        // What the hand does on is nothing.
        await hand.moveBy(const Offset(40, 0));
        await hand.up();
        await desk.settle();
        expect(await desk.everything(), was);
        expect(desk.steps, isEmpty);
        await closeShell(tester);
      });

      testOn(system, 'Shift keeps a drag level', (tester) async {
        final desk = await openDesk(tester, copyOf(tmp, 'book.pdf'), Tool.edit);
        await desk.pickLine(0, 'The quick');
        final was = desk.picked.box;
        final hand = await tester.startGesture(
          desk.at(0, was.left + 20, was.top + 6),
          kind: PointerDeviceKind.mouse,
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await hand.moveBy(Offset(100 * desk.zoom, 9 * desk.zoom));
        await tester.pump();
        await hand.up();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await desk.settle();
        expect(desk.picked.box.left, closeTo(was.left + 100, 6));
        expect(desk.picked.box.top, closeTo(was.top, 0.05));
        await closeShell(tester);
      });

      testOn(system, 'the menu key opens the menu of what is picked', (
        tester,
      ) async {
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        await desk.pickLine(0, 'The mill stands');
        await pressKey(tester, LogicalKeyboardKey.contextMenu);
        expect(find.byKey(const ValueKey('run-on')), findsOneWidget);
        await pressKey(tester, LogicalKeyboardKey.escape);
        expect(find.byKey(const ValueKey('run-on')), findsNothing);
        await closeShell(tester);
      });
    });

    group('a text field keeps its own keys', () {
      testOn(system, 'the find bar', (tester) async {
        final clip = Clip(tester);
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        await desk.pickLine(0, 'The mill stands');
        await pressKey(tester, LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 500));
        await desk.settle();
        final steps = desk.steps;
        expect(steps, hasLength(1));
        await pressKey(tester, LogicalKeyboardKey.keyF, command: true);
        await tester.enterText(
          find.byKey(const ValueKey('find-field')),
          'mill',
        );
        await tester.pump(const Duration(milliseconds: 300));
        await desk.settle();
        final text = field(tester, 'find-field').controller;
        // What is copied is what is selected here, not what is picked there.
        text.selection = const TextSelection(baseOffset: 0, extentOffset: 3);
        await tester.pump();
        await pressKey(tester, LogicalKeyboardKey.keyC, command: true);
        expect(clip.copied, 'mil');
        await pressKey(tester, LogicalKeyboardKey.keyA, command: true);
        expect(text.selection.extentOffset, 4);
        text.selection = const TextSelection.collapsed(offset: 0);
        await tester.pump();
        if (mac) {
          // A Mac gives the key to its text system, which answers with what
          // is to be done.
          await tester.testTextInput.receiveAction(TextInputAction.none);
        } else {
          await pressKey(tester, LogicalKeyboardKey.delete);
          expect(text.text, 'ill');
        }
        await pressKey(tester, LogicalKeyboardKey.keyZ, command: true);
        expect(desk.steps, steps);
        expect(desk.session.picked, isNotNull);
        await closeShell(tester);
      });

      testOn(system, 'Enter goes on in what was found, Shift Enter back', (
        tester,
      ) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        final session = sessionOf(shell);
        // With nothing looked for yet it asks for the words.
        await (mac
            ? pressKey(tester, LogicalKeyboardKey.keyG, command: true)
            : pressKey(tester, LogicalKeyboardKey.f3));
        await tester.enterText(
          find.byKey(const ValueKey('find-field')),
          'mill',
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        expect(session.hits.length, greaterThan(3));
        expect(session.hitAt, 0);
        Future<void> enter() async {
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pumpAndSettle();
        }

        await enter();
        await enter();
        expect(session.hitAt, 2);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await enter();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        expect(session.hitAt, 1);
        await pressKey(tester, LogicalKeyboardKey.keyG, command: true);
        expect(session.hitAt, 2);
        await pressKey(
          tester,
          LogicalKeyboardKey.keyG,
          command: true,
          shift: true,
        );
        expect(session.hitAt, 1);
        await closeShell(tester);
      });
    });

    testOn(system, 'Tab goes through the fields of a form', (tester) async {
      final desk = await openDesk(tester, copyOf(tmp, 'form.pdf'), Tool.read);
      final session = desk.session;
      String now() => (session.picked! as PickedField).field.name;
      await desk.click(0, 200, 114);
      expect(now(), 'name');
      await tester.enterText(find.byKey(const ValueKey('field-text')), 'Ada');
      await pressKey(tester, LogicalKeyboardKey.tab);
      expect(now(), 'agree');
      expect(session.fieldsNow(0).first.value, 'Ada');
      // Space ticks it, as in any form.
      await pressKey(tester, LogicalKeyboardKey.space);
      expect(session.fieldsNow(0)[1].on, isTrue);
      await pressKey(tester, LogicalKeyboardKey.tab);
      expect(now(), 'city');
      await pressKey(tester, LogicalKeyboardKey.tab);
      expect(now(), 'name');
      await pressKey(tester, LogicalKeyboardKey.tab, shift: true);
      expect(now(), 'city');
      await closeShell(tester);
    });

    group('typing on a page', () {
      Future<Desk> typing(WidgetTester tester) async {
        final desk = await openDesk(
          tester,
          copyOf(tmp, 'pages.pdf'),
          Tool.edit,
        );
        await desk.clickLine(0, 'before the road');
        await desk.caretBefore('road and before');
        return desk;
      }

      /// Where line [slot] of what is typed in starts and ends.
      (int, int) line(Desk desk, int slot) {
        final para = desk.typing.para;
        return (para.offsetOf(slot, 0), para.offsetOf(slot, para.len[slot]));
      }

      // What a Mac's text system asks for when Command and an arrow are down.
      Future<void> asks(WidgetTester tester, String selector) async {
        final input = tester.testTextInput;
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          SystemChannels.textInput.name,
          SystemChannels.textInput.codec.encodeMethodCall(
            MethodCall('TextInputClient.performSelectors', [
              (input.log
                      .lastWhere((c) => c.method == 'TextInput.setClient')
                      .arguments
                  as List)[0],
              [selector],
            ]),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      testOn(system, 'the ends of the line as it is drawn', (tester) async {
        final desk = await typing(tester);
        final t = desk.typing;
        final (from, to) = line(desk, 1);
        if (mac) {
          await asks(tester, 'moveToRightEndOfLine:');
          expect((t.base, t.extent), (to, to));
          await asks(tester, 'moveToLeftEndOfLineAndModifySelection:');
          expect((t.base, t.extent), (to, from));
        } else {
          await pressKey(tester, LogicalKeyboardKey.end);
          expect((t.base, t.extent), (to, to));
          await pressKey(tester, LogicalKeyboardKey.home, shift: true);
          expect((t.base, t.extent), (to, from));
          await pressKey(tester, LogicalKeyboardKey.home);
          expect((t.base, t.extent), (from, from));
        }
        await closeShell(tester);
      });

      testOn(system, 'by paragraphs', (tester) async {
        final desk = await typing(tester);
        final words = desk.typing.want;
        Future<void> press(LogicalKeyboardKey key) =>
            pressKey(tester, key, control: !mac, alt: mac);
        await press(LogicalKeyboardKey.arrowUp);
        expect(desk.typing.want, words);
        expect(desk.typing.extent, 0);
        await press(LogicalKeyboardKey.arrowDown);
        if (mac) {
          // To its end first, then to that of the next one.
          expect(desk.typing.extent, words.length);
          await press(LogicalKeyboardKey.arrowDown);
          expect(desk.typing.want, startsWith('In those days'));
          expect(desk.typing.extent, desk.typing.want.length);
        } else {
          expect(desk.typing.want, startsWith('In those days'));
          expect(desk.typing.extent, 0);
          await press(LogicalKeyboardKey.arrowUp);
          expect(desk.typing.want, words);
          expect(desk.typing.extent, 0);
        }
        await closeShell(tester);
      });

      testOn(system, 'Page Down leaves the caret where it is', (tester) async {
        final desk = await typing(tester);
        final at = desk.typing.extent, was = pages(tester).pixels;
        await pressKey(tester, LogicalKeyboardKey.pageDown);
        expect(pages(tester).pixels, greaterThan(was));
        expect(desk.typing.extent, at);
        // And it is still typed in: the next letter brings it back.
        expect(desk.hasKeys, isTrue);
        await closeShell(tester);
      });

      testOn(system, 'the size of letters a step up and down', (tester) async {
        final desk = await typing(tester);
        final session = desk.session;
        final was = session.typedStyle.size!;
        await pressKey(
          tester,
          LogicalKeyboardKey.period,
          command: true,
          shift: true,
        );
        await desk.moment();
        final larger = session.typedStyle.size!;
        expect(larger, greaterThan(was));
        await pressKey(
          tester,
          LogicalKeyboardKey.comma,
          command: true,
          shift: true,
        );
        await desk.moment();
        expect(session.typedStyle.size, lessThan(larger));
        await closeShell(tester);
      });
    });
  }

  testOn(_windows, 'Ctrl F4 closes the file too', (tester) async {
    final shell = await openShell(tester, file: data('book.pdf'));
    await pressKey(tester, LogicalKeyboardKey.f4, command: true);
    expect(shell.session, isNull);
    await closeShell(tester);
  });

  testOn(_linux, 'Ctrl Q quits, and F9 is for the sidebar', (tester) async {
    final shell = await openShell(tester, file: data('book.pdf'));
    var quits = 0;
    shell.quit = () => quits++;
    expect(find.byKey(const ValueKey('side-open')), findsOneWidget);
    await pressKey(tester, LogicalKeyboardKey.f9);
    expect(find.byKey(const ValueKey('side-open')), findsNothing);
    await pressKey(tester, LogicalKeyboardKey.f9);
    expect(find.byKey(const ValueKey('side-open')), findsOneWidget);
    await pressKey(tester, LogicalKeyboardKey.keyQ, command: true);
    expect(quits, 1);
    await closeShell(tester);
  });

  testOn(_mac, '⌘E looks for what is selected', (tester) async {
    final desk = await openDesk(tester, data('pages.pdf'), Tool.read);
    final session = desk.session;
    final b = (await desk.line(0, 'before the road')).quad.bounds;
    // The first word of the line.
    final at = desk.at(0, b.left + 8, (b.top + b.bottom) / 2);
    await tester.tapAt(at, kind: PointerDeviceKind.mouse);
    await tester.tapAt(at, kind: PointerDeviceKind.mouse);
    await desk.settle();
    expect((session.picked! as PickedText).text, 'before');
    await pressKey(tester, LogicalKeyboardKey.keyE, command: true);
    expect(session.query, 'before');
    expect(field(tester, 'find-field').controller.text, 'before');
    await closeShell(tester);
  });

  test('keys are written as each system writes them', () {
    final here = AppKeys.mac;
    addTearDown(() => AppKeys.mac = here);
    AppKeys.mac = false;
    expect(keyName('Ctrl Shift S'), 'Ctrl Shift S');
    AppKeys.mac = true;
    expect(keyName('Ctrl Shift S'), '⇧⌘S');
    expect(keyName('Alt Ctrl G'), '⌥⌘G');
    expect(keyName('Control Ctrl S'), '⌃⌘S');
    expect(keyName('Ctrl Enter'), '⌘ Return');
    expect(keyName('Ctrl B  Ctrl I'), '⌘B  ⌘I');
    expect(keyName('Alt Up'), '⌥↑');
    expect(keyName('F1'), 'F1');
  });
}
