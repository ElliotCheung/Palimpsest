/// The mouse pointer over each kind of thing, as each system shows it.
/// docs/keys-and-pointers.md says where the rules come from.
library;

import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/pointers.dart';

import 'support.dart';

/// The mouse over the window, and the pointer it shows there.
class Mouse {
  final Desk desk;
  final TestGesture hand;
  Mouse._(this.desk, this.hand);

  static const _device = 9;

  static Future<Mouse> over(Desk desk) async {
    // Not the one that a click of a test is made with.
    final hand = TestGesture(
      dispatcher: desk.tester.sendEventToBinding,
      kind: PointerDeviceKind.mouse,
      device: _device,
      pointer: 900,
    );
    await hand.addPointer(location: const Offset(1, 1));
    addTearDown(hand.removePointer);
    return Mouse._(desk, hand);
  }

  /// The pointer at rest where the mouse is.
  MouseCursor? get shown =>
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(_device);

  Future<MouseCursor?> to(Offset at) async {
    await hand.moveTo(at);
    await desk.settle();
    // What stands on the page may have been read only now.
    await desk.tester.pump(const Duration(milliseconds: 200));
    await desk.settle();
    return shown;
  }

  Future<MouseCursor?> at(int page, double x, double y) =>
      to(desk.at(page, x, y));

  Future<MouseCursor?> on(Finder thing) => to(desk.tester.getCenter(thing));
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('palimpsest-pointer'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<(Desk, Mouse)> open(
    WidgetTester tester,
    String file,
    Tool tool, {
    int page = 0,
  }) async {
    final desk = await openDesk(tester, copyOf(tmp, file), tool, page: page);
    return (desk, await Mouse.over(desk));
  }

  for (final system in systems) {
    final mac = system == TargetPlatform.macOS;
    // What can be moved, and what is: each system has its own for it.
    final movable = mac ? SystemMouseCursors.grab : SystemMouseCursors.move;
    final moving = mac ? SystemMouseCursors.grabbing : SystemMouseCursors.move;
    MouseCursor corner(FrameEdge edge, MouseCursor elsewhere) =>
        mac ? MacFramePointer(edge) : elsewhere;

    testOn(system, 'while reading', (tester) async {
      final (desk, mouse) = await open(tester, 'book.pdf', Tool.read);
      // Words are selected; empty paper is not for anything.
      expect(await mouse.at(0, 150, 116), SystemMouseCursors.text);
      expect(await mouse.at(0, 450, 600), SystemMouseCursors.basic);
      expect(await mouse.at(0, 150, 250), SystemMouseCursors.basic);
      // Both links, to a page and to an address.
      expect(await mouse.at(0, 100, 330), SystemMouseCursors.click);
      expect(await mouse.at(0, 100, 360), SystemMouseCursors.click);
      // Buttons are no links.
      for (final key in [
        'bar-undo',
        'bar-file',
        'side-open',
        'tool-Tool.edit',
      ]) {
        expect(
          await mouse.on(find.byKey(ValueKey(key))),
          SystemMouseCursors.basic,
          reason: key,
        );
      }
      expect(desk.session.picked, isNull);
      await closeShell(tester);
    });

    testOn(system, 'over the fields of a form', (tester) async {
      final (_, mouse) = await open(tester, 'form.pdf', Tool.read);
      expect(await mouse.at(0, 300, 114), SystemMouseCursors.text);
      expect(await mouse.at(0, 157, 151), SystemMouseCursors.basic);
      expect(await mouse.at(0, 300, 194), SystemMouseCursors.basic);
      await closeShell(tester);
    });

    testOn(system, 'while editing, over words, a picture and a block', (
      tester,
    ) async {
      final (desk, mouse) = await open(tester, 'book.pdf', Tool.edit);
      expect(await mouse.at(0, 150, 116), SystemMouseCursors.text);
      // Between two lines of a paragraph as on them.
      expect(await mouse.at(0, 150, 123.7), SystemMouseCursors.text);
      expect(await mouse.at(0, 450, 600), SystemMouseCursors.basic);
      expect(await mouse.at(0, 150, 250), movable);
      // The edge of the paragraph's frame, and the grip beside it.
      final box = PickedBlock.of(
        await desk.session.model(0),
        await desk.line(0, 'The quick'),
      ).box;
      expect(
        await mouse.to(desk.at(0, box.left, box.top + 8) - const Offset(6, 0)),
        movable,
      );
      expect(
        await mouse.to(desk.at(0, box.left, box.top + 4) - const Offset(16, 0)),
        movable,
      );
      // With Alt a line of it is moved, and Ctrl follows a link.
      await mouse.at(0, 150, 116);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await desk.settle();
      expect(mouse.shown, movable);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await desk.settle();
      expect(mouse.shown, SystemMouseCursors.text);
      await mouse.at(0, 100, 330);
      expect(mouse.shown, SystemMouseCursors.basic);
      await tester.sendKeyDownEvent(commandKey);
      await desk.settle();
      expect(mouse.shown, SystemMouseCursors.click);
      await tester.sendKeyUpEvent(commandKey);
      await closeShell(tester);
    });

    testOn(system, 'while a block is moved', (tester) async {
      final (desk, mouse) = await open(tester, 'book.pdf', Tool.edit);
      await desk.pickLine(0, 'The quick');
      // What is picked goes wherever it is taken hold of, by its words too.
      expect(await mouse.at(0, 150, 116), movable);
      await mouse.hand.down(desk.at(0, 150, 116));
      await tester.pump();
      expect(mouse.shown, moving);
      await mouse.hand.moveBy(const Offset(30, 40));
      await mouse.hand.moveBy(const Offset(30, 40));
      await tester.pump();
      expect(mouse.shown, moving);
      // Over the words of the bar at the top it still is held.
      await mouse.hand.moveTo(
        tester.getCenter(find.byKey(const ValueKey('bar-file'))),
      );
      await tester.pump();
      expect(mouse.shown, moving);
      await mouse.hand.moveTo(desk.at(0, 200, 180));
      await mouse.hand.up();
      await desk.settle();
      expect(await mouse.at(0, 200, 180), movable);
      await closeShell(tester);
    });

    testOn(system, 'on the handles of a block', (tester) async {
      final (desk, mouse) = await open(tester, 'pages.pdf', Tool.edit);
      await desk.pickLine(0, 'The mill stands');
      final part = desk.picked.para!.parts[desk.picked.part];
      final right = desk.handle(part);
      expect(
        await mouse.to(right),
        corner(FrameEdge.right, SystemMouseCursors.resizeLeftRight),
      );
      expect(
        await mouse.to(desk.handle(part, foot: true)),
        corner(FrameEdge.bottom, SystemMouseCursors.resizeUpDown),
      );
      // It goes on while the edge is pulled, wherever the hand is.
      await mouse.hand.moveTo(right);
      await mouse.hand.down(right);
      await mouse.hand.moveBy(const Offset(-20, 30));
      await mouse.hand.moveBy(const Offset(-20, 60));
      await tester.pump();
      expect(
        mouse.shown,
        corner(FrameEdge.right, SystemMouseCursors.resizeLeftRight),
      );
      await mouse.hand.up();
      await desk.settle();
      await closeShell(tester);
    });

    testOn(system, 'on the corners of a picture', (tester) async {
      final (desk, mouse) = await open(tester, 'book.pdf', Tool.edit);
      await desk.click(0, 150, 250);
      expect(desk.session.picked, isA<PickedDrawing>());
      for (final (x, y, edge, elsewhere) in [
        (
          72.0,
          200.0,
          FrameEdge.topLeft,
          SystemMouseCursors.resizeUpLeftDownRight,
        ),
        (
          272.0,
          200.0,
          FrameEdge.topRight,
          SystemMouseCursors.resizeUpRightDownLeft,
        ),
        (
          272.0,
          300.0,
          FrameEdge.bottomRight,
          SystemMouseCursors.resizeUpLeftDownRight,
        ),
        (
          72.0,
          300.0,
          FrameEdge.bottomLeft,
          SystemMouseCursors.resizeUpRightDownLeft,
        ),
      ]) {
        expect(
          await mouse.at(0, x, y),
          corner(edge, elsewhere),
          reason: edge.name,
        );
      }
      await closeShell(tester);
    });

    testOn(system, 'while something waits to be put on a page', (tester) async {
      final (desk, mouse) = await open(tester, 'pages.pdf', Tool.edit, page: 2);
      final session = desk.session;
      session.placing = const PlacingText();
      await desk.settle();
      expect(await mouse.at(2, 100, 200), SystemMouseCursors.precise);
      session.placing = const PlacingMark('highlight');
      await desk.settle();
      expect(await mouse.at(2, 100, 200), SystemMouseCursors.text);
      expect(await mouse.at(2, 20, 495), SystemMouseCursors.basic);
      // A text runs on in a block further on, never in one before it.
      final model = await session.model(2);
      final line = model.lines.firstWhere((l) => l.text.length > 30);
      session.placing = PlacingBlock(PickedBlock.of(model, line));
      await desk.settle();
      expect(await mouse.at(2, 100, 200), SystemMouseCursors.precise);
      session.goTo(1, y: 200);
      await desk.settle();
      expect(await mouse.at(1, 100, 200), SystemMouseCursors.forbidden);
      session.placing = null;
      await desk.settle();
      await closeShell(tester);
    });

    testOn(system, 'a file that may not be changed offers no moving', (
      tester,
    ) async {
      final (_, mouse) = await open(tester, 'enc-owner.pdf', Tool.edit);
      expect(await mouse.at(0, 200, 203), SystemMouseCursors.basic);
      expect(await mouse.at(0, 150, 460), SystemMouseCursors.basic);
      await closeShell(tester);
    });

    testOn(system, 'the page goes on under a mouse that rests', (tester) async {
      final (desk, mouse) = await open(tester, 'book.pdf', Tool.read);
      expect(await mouse.at(0, 150, 600), SystemMouseCursors.basic);
      // The words of the page after it come to where the mouse is.
      final list = tester.widget<ListView>(find.byKey(const ValueKey('pages')));
      list.controller!.jumpTo(
        list.controller!.offset + (842 - 600 + 116) * desk.zoom + 16,
      );
      await desk.settle();
      await tester.pump(const Duration(milliseconds: 200));
      await desk.settle();
      expect(mouse.shown, SystemMouseCursors.text);
      await closeShell(tester);
    });
  }

  testOn(TargetPlatform.macOS, 'a Mac is asked for its frame pointers', (
    tester,
  ) async {
    final asked = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(MacFramePointer.channel, (call) async {
      asked.add('${call.method} ${call.arguments}');
      return true;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(MacFramePointer.channel, null),
    );
    final (desk, mouse) = await open(tester, 'book.pdf', Tool.edit);
    await desk.click(0, 150, 250);
    await mouse.at(0, 272, 300);
    expect(asked.toSet(), {'frame bottomRight'});
    await closeShell(tester);
  });

  test('every edge has a pointer Flutter can show on a Mac', () {
    // The others fall back to the plain arrow there
    // (FlutterMouseCursorPlugin.mm).
    final known = {
      SystemMouseCursors.resizeLeftRight,
      SystemMouseCursors.resizeUpDown,
    };
    for (final edge in FrameEdge.values) {
      expect(known, contains(MacFramePointer(edge).nearest));
    }
  });
}
