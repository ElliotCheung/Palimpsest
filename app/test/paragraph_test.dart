// A paragraph's block sized by the handles of its frame, split and joined
// where the caret or the mouse is, and typing that runs from page to page:
// the window on the made-up book testdata/pages.pdf, with the real engine and
// a mouse on Windows, which is where a click elsewhere takes the keys away.
import 'dart:async';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/shell.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import 'support.dart';

/// The engine, told to wait before it does one kind of thing.
class _Waiting extends DirectEngine {
  String? op;
  var gate = Completer<void>();

  @override
  Future<Json> call(String op, [Json arguments = const {}]) async {
    if (op == this.op) await gate.future;
    return super.call(op, arguments);
  }
}

/// The engine, with answers that do not say where the text stands now.
class _Silent extends DirectEngine {
  @override
  Future<Json> call(String op, [Json arguments = const {}]) async {
    final r = await super.call(op, arguments);
    return op == 'type' || op == 'style' ? ({...r}..remove('para')) : r;
  }
}

/// A file open in the window, and what the hands do there.
class _Desk {
  final WidgetTester tester;
  final AppShellState shell;
  _Desk(this.tester, this.shell);

  DocSession get session => shell.session!;
  Typing get typing => session.typing!;
  PickedBlock get picked => session.picked! as PickedBlock;

  Finder sheet(int page) => find.byKey(ValueKey('page-$page'));
  double get zoom =>
      tester.getSize(sheet(session.page)).width /
      session.info.sizes[session.page].$1;

  /// Where a point of [page] (in points) is on the screen.
  Offset at(int page, double x, double y) =>
      tester.getTopLeft(sheet(page)) + Offset(x, y) * zoom;

  Future<void> settle() => tester.pumpAndSettle();

  /// A moment later: the keys have come back from the bar under the pages.
  Future<void> moment() async {
    await tester.pump(const Duration(milliseconds: 200));
    await settle();
  }

  Future<void> tap(String key) async {
    await tester.tap(
      find.byKey(ValueKey(key)),
      kind: PointerDeviceKind.mouse,
      warnIfMissed: true,
    );
    await settle();
  }

  Future<void> use(Tool tool) => tap('tool-$tool');

  Future<void> click(int page, double x, double y) async {
    await tester.tapAt(at(page, x, y), kind: PointerDeviceKind.mouse);
    await settle();
  }

  /// The first line of [page] that starts with [words].
  Future<PageLine> line(int page, String words) async => (await session.model(
    page,
  )).lines.firstWhere((l) => l.text.startsWith(words));

  /// A click in the middle of the line of [page] that starts with [words].
  Future<void> clickLine(int page, String words) async {
    final b = (await line(page, words)).quad.bounds;
    await click(page, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
  }

  EditableText get field =>
      tester.widget<EditableText>(find.byKey(const ValueKey('page-typing')));
  bool get hasKeys => field.focusNode.hasFocus;

  /// Puts the caret before [words] of the text that is typed in.
  Future<void> caretBefore(String words) async {
    final at = typing.want.indexOf(words);
    expect(at, isNonNegative, reason: words);
    session.moveCaret(at, at);
    await settle();
  }

  /// Types where the caret is, letter by letter.
  Future<void> type(String letters, {bool wait = true}) async {
    for (final letter in letters.split('')) {
      final now = field.controller.value, on = now.selection;
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: now.text.replaceRange(on.start, on.end, letter),
          selection: TextSelection.collapsed(offset: on.start + 1),
        ),
      );
      await tester.pump();
    }
    if (wait) await settle();
  }

  /// Presses [key]. With [command], together with the key that goes with a
  /// letter on the computer the test runs on, Control or a Mac's Command:
  /// host.dart asks the computer, not the platform a test is set to.
  Future<void> press(
    LogicalKeyboardKey key, {
    bool control = false,
    bool command = false,
  }) async {
    final held = command && Platform.isMacOS
        ? LogicalKeyboardKey.metaLeft
        : control || command
        ? LogicalKeyboardKey.controlLeft
        : null;
    if (held != null) await tester.sendKeyDownEvent(held);
    await tester.sendKeyEvent(key);
    if (held != null) await tester.sendKeyUpEvent(held);
    await settle();
  }

  /// Where the frame of [part] is taken hold of: at the middle of its right
  /// or left side, or of its foot.
  Offset handle(ParaPart part, {bool left = false, bool foot = false}) {
    final b = part.box;
    return foot
        ? at(part.page, (b.left + b.right) / 2, b.bottom) + const Offset(0, 2)
        : at(part.page, left ? b.left : b.right, (b.top + b.bottom) / 2) +
              Offset(left ? -6 : 6, 0);
  }

  Future<void> drag(Offset from, double dx, double dy) async {
    await tester.dragFrom(
      from,
      Offset(dx, dy) * zoom,
      kind: PointerDeviceKind.mouse,
    );
    await settle();
  }

  /// Every line of the file with its place, page by page.
  Future<List<(int, String, double, double)>> everything() async => [
    for (var page = 0; page < session.pageCount; page++)
      for (final l in (await session.model(page)).lines)
        (page, l.text, l.quad.bounds.left, l.quad.bounds.top),
  ];

  List<String> get steps => [
    for (final note in session.steps.take(session.stepsStanding)) note.words,
  ];

  String said(String key) =>
      tester.widget<Text>(find.byKey(ValueKey(key))).data!;
}

void main() {
  late Directory tmp;
  setUpAll(
    () => tmp = Directory.systemTemp.createTempSync('palimpsest_para_test'),
  );
  tearDownAll(() => tmp.deleteSync(recursive: true));

  /// The book open at [page], small enough for two pages to be in view.
  Future<_Desk> open(
    WidgetTester tester,
    Tool tool, {
    String file = 'pages.pdf',
    int page = 0,
    DirectEngine? engine,
  }) async {
    final shell = await openShell(
      tester,
      file: copyOf(tmp, file),
      engine: engine,
    );
    final desk = _Desk(tester, shell);
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byTooltip('Smaller (Ctrl −)'));
      await tester.pumpAndSettle();
    }
    await desk.use(tool);
    if (page > 0) {
      desk.session.goTo(page);
      await tester.pumpAndSettle();
    }
    return desk;
  }

  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  group('a block sized by its handles', () {
    testWidgets('a picked paragraph is set to the width it is dragged to', (
      tester,
    ) async {
      final desk = await open(tester, Tool.move, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      final was = desk.picked.para!, box = was.parts.single.box;
      expect(desk.picked.lines.length, 8);
      expect(desk.said('block-note'), startsWith('8 lines  ·  264 × '));
      expect(desk.said('block-note'), contains('a handle of its frame'));

      // The pointer says what the handle is for.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.moveTo(desk.handle(was.parts.single));
      await tester.pump();
      MouseCursor? cursor() =>
          RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);
      expect(cursor(), SystemMouseCursors.resizeLeftRight);
      await mouse.moveTo(desk.handle(was.parts.single, foot: true));
      await tester.pump();
      expect(cursor(), SystemMouseCursors.resizeUpDown);

      await desk.drag(desk.handle(was.parts.single), -60, 0);
      final now = desk.picked.para!;
      expect(now.text, was.text);
      expect(now.parts.first.box.left, closeTo(box.left, 0.1));
      expect(now.parts.first.box.right, closeTo(box.right - 60, 0.5));
      expect(now.lines.length, greaterThan(was.lines.length));
      for (final l in desk.picked.lines) {
        expect(l.quad.bounds.right, lessThan(box.right - 59));
      }
      expect(desk.said('block-note'), contains('204 × '));
      expect(desk.steps, ['Resized a paragraph on page 2']);

      // The other side, from the paragraph as it stands now.
      await desk.drag(desk.handle(now.parts.first, left: true), 20, 0);
      final again = desk.picked.para!.parts.first.box;
      expect(again.left, closeTo(box.left + 20, 0.5));
      expect(again.right, closeTo(box.right - 60, 0.5));
      expect(session.stepsStanding, 2);
      await desk.tap('bar-undo');
      await desk.tap('bar-undo');
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('its foot sets the lines further apart', (tester) async {
      final desk = await open(tester, Tool.move, page: 1);
      await desk.clickLine(1, 'The boats had names');
      final was = desk.picked.para!, had = desk.picked.lines;
      await desk.drag(desk.handle(was.parts.single, foot: true), 0, 28);
      final now = desk.picked;
      expect(now.para!.text, was.text);
      expect(
        [for (final l in now.lines) l.text],
        [for (final l in had) l.text],
      );
      expect(
        now.lines[1].quad.bounds.top - now.lines[0].quad.bounds.top,
        closeTo(13 + 28 / 7, 0.2),
      );
      // Together again, as close as the letters allow: that is said.
      await desk.drag(desk.handle(now.para!.parts.single, foot: true), 0, -110);
      expect(
        desk.said('block-note'),
        contains('The lines are as close together as the letters allow.'),
      );
      await closeShell(tester);
    }, variant: windows);

    testWidgets('the page follows the hand, and Escape puts it back', (
      tester,
    ) async {
      final desk = await open(tester, Tool.move, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      final part = desk.picked.para!.parts.single;
      final hand = await tester.startGesture(
        desk.handle(part),
        kind: PointerDeviceKind.mouse,
      );
      for (final by in [-10.0, -30.0, -20.0]) {
        await hand.moveBy(Offset(by * desk.zoom, 0));
        await desk.settle();
      }
      expect(session.shaping, isNotNull);
      expect(session.shaping!.live, isTrue);
      expect(await desk.everything(), isNot(before));
      expect(desk.picked.para!.parts.first.box.right, closeTo(252, 0.5));
      // However many moves the hand made, it is one step.
      expect(session.stepsStanding, 1);
      await desk.press(LogicalKeyboardKey.escape);
      expect(session.shaping, isNull);
      expect(session.stepsStanding, 0);
      expect(await desk.everything(), before);
      // The hand has nothing any more, until it takes hold again.
      await hand.moveBy(const Offset(-20, 0));
      await hand.up();
      await desk.settle();
      expect(await desk.everything(), before);
      expect(session.changed, isFalse);
      expect(desk.picked.para!.parts.single.box.right, part.box.right);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a paragraph is sized while it is typed in', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      await desk.caretBefore('had names');
      await desk.type('all ');
      expect(desk.hasKeys, isTrue);
      final part = desk.typing.para.parts.single;
      await desk.drag(desk.handle(part), -50, 0);
      // The typing goes on in it: the keys never left the page.
      expect(desk.hasKeys, isTrue);
      expect(desk.typing.para.parts.first.box.right, closeTo(262, 0.5));
      expect(desk.typing.want, startsWith('The boats all had names'));
      expect(desk.typing.extent, 'The boats all '.length);
      // Escape lets go of the block only: the typing goes on as it was.
      final sized = desk.typing;
      final hand = await tester.startGesture(
        desk.handle(sized.para.parts.first),
        kind: PointerDeviceKind.mouse,
      );
      await hand.moveBy(const Offset(-20, 0));
      await hand.moveBy(const Offset(-40, 0));
      await desk.settle();
      expect(session.shaping!.live, isTrue);
      await desk.press(LogicalKeyboardKey.escape);
      expect(session.shaping, isNull);
      expect(session.typing, same(sized));
      expect(sized.para.parts.first.box.right, closeTo(262, 0.5));
      await hand.up();
      await desk.settle();
      expect(session.stepsStanding, 2);
      await desk.type('once ');
      expect(desk.typing.trouble, isNull);
      expect(desk.typing.para.text, startsWith('The boats all once had names'));
      expect(desk.typing.para.parts.first.box.right, closeTo(262, 0.5));
      await desk.tap('typing-done');
      expect(session.typing, isNull);
      expect(desk.steps, [
        'Changed text on page 2',
        'Resized a paragraph on page 2',
        'Changed text on page 2',
      ]);
      for (var i = 0; i < 3; i++) {
        await desk.tap('bar-undo');
      }
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('one on two pages is as wide on both, from either', (
      tester,
    ) async {
      final desk = await open(tester, Tool.move);
      await desk.clickLine(0, 'Most of what follows');
      final para = desk.picked.para!;
      expect(para.pages, [0, 0, 1, 1, 1]);
      expect(desk.picked.lines.length, 2);
      expect(desk.said('block-note'), contains('The rest of it is on page 2'));
      // Taken hold of on the page it goes on on.
      final rest = (await desk.session.model(1)).lines[para.lines[3]];
      final b = rest.quad.bounds;
      await desk.click(1, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      expect(desk.picked.page, 1);
      expect(desk.picked.lines.length, 3);
      await desk.drag(desk.handle(desk.picked.para!.parts[1]), -40, 0);
      final now = desk.picked.para!;
      expect(desk.picked.page, 1);
      expect(now.text, para.text);
      expect([for (final p in now.parts) p.page], [0, 1]);
      for (final part in now.parts) {
        expect(part.box.right, closeTo(272, 0.5));
      }
      expect(desk.steps, ['Resized a paragraph on page 2']);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a handle that is only clicked changes nothing', (
      tester,
    ) async {
      final desk = await open(tester, Tool.edit, page: 1);
      await desk.clickLine(1, 'The boats had names');
      final t = desk.typing;
      await tester.tapAt(
        desk.handle(t.para.parts.single),
        kind: PointerDeviceKind.mouse,
      );
      await desk.settle();
      expect(desk.session.typing, same(t));
      expect(desk.hasKeys, isTrue);
      expect(desk.session.changed, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a hand quicker than the engine gets what it asked for last', (
      tester,
    ) async {
      final engine = _Waiting()..op = 'shape';
      final desk = await open(tester, Tool.move, page: 1, engine: engine);
      await desk.clickLine(1, 'The boats had names');
      final box = desk.picked.para!.parts.single.box;
      final hand = await tester.startGesture(
        desk.handle(desk.picked.para!.parts.single),
        kind: PointerDeviceKind.mouse,
      );
      for (final by in [-10.0, -40.0, -10.0]) {
        await hand.moveBy(Offset(by * desk.zoom, 0));
        await tester.pump();
      }
      await hand.up();
      await tester.pump();
      // The engine is at the first of it still.
      expect(desk.session.shaping, isNotNull);
      expect(desk.picked.para!.parts.single.box.right, box.right);
      engine.gate.complete();
      await desk.settle();
      expect(desk.session.shaping, isNull);
      expect(
        desk.picked.para!.parts.first.box.right,
        closeTo(box.right - 60, 0.5),
      );
      expect(desk.steps, ['Resized a paragraph on page 2']);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what is typed while the hand holds a block comes after it', (
      tester,
    ) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      await desk.caretBefore('had names');
      final hand = await tester.startGesture(
        desk.handle(desk.typing.para.parts.single),
        kind: PointerDeviceKind.mouse,
      );
      await hand.moveBy(Offset(-20 * desk.zoom, 0));
      await hand.moveBy(Offset(-30 * desk.zoom, 0));
      await desk.settle();
      await desk.type('all ');
      expect(desk.typing.want, startsWith('The boats all had names'));
      expect(desk.typing.para.text, startsWith('The boats had names'));
      await hand.up();
      await desk.settle();
      expect(desk.typing.para.text, startsWith('The boats all had names'));
      expect(desk.typing.para.parts.first.box.right, closeTo(262, 0.5));
      expect(desk.typing.extent, 'The boats all '.length);
      await desk.tap('typing-done');
      expect(desk.steps, [
        'Resized a paragraph on page 2',
        'Changed text on page 2',
      ]);
      await desk.tap('bar-undo');
      await desk.tap('bar-undo');
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('in a file its owner lets nobody change there are none', (
      tester,
    ) async {
      final shell = await openShell(tester, file: data('enc-user.pdf'));
      final desk = _Desk(tester, shell);
      await tester.enterText(
        find.byKey(const ValueKey('locked-password')),
        'open sesame',
      );
      await tester.pump();
      await desk.tap('locked-open');
      expect(desk.session.info.mayChange, isFalse);
      await desk.use(Tool.move);
      final line = (await desk.session.model(0)).lines.first;
      await desk.clickLine(0, line.text);
      final para = desk.picked.para!;
      expect(para.parts, isNotEmpty);
      final before = await desk.everything();
      await desk.drag(desk.handle(para.parts.first), -40, 0);
      expect(desk.session.shaping, isNull);
      expect(desk.session.changed, isFalse);
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('nor has the row of a table', (tester) async {
      final desk = await open(tester, Tool.move, file: 'latex.pdf');
      final row = await desk.line(0, 'Sand');
      final b = row.quad.bounds;
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      expect(desk.picked.para!.fixed, contains('as in a table'));
      expect(desk.picked.part, -1);
      expect(desk.said('block-note'), isNot(contains('handle')));
      expect(
        tester
            .widget<DropDownButton>(find.byKey(const ValueKey('block-join')))
            .disabled,
        isTrue,
      );
      await closeShell(tester);
    }, variant: windows);
  });

  group('typing from page to page', () {
    testWidgets('one paragraph, whichever page is clicked', (tester) async {
      final desk = await open(tester, Tool.edit);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(0, 'Most of what follows');
      final t = desk.typing;
      expect(t.para.pages, [0, 0, 1, 1, 1]);
      expect(t.original, endsWith('only a guess with its hat on.'));
      expect(find.textContaining('Pages 1 and 2'), findsOneWidget);
      expect(session.caret!.$1, 0);
      // A click on the next page moves the caret there: the same typing.
      final rest = (await session.model(1)).lines[t.para.lines[3]];
      final b = rest.quad.bounds;
      await desk.click(1, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      expect(session.typing, same(t));
      expect(session.caret!.$1, 1);
      expect(t.para.placeOf(t.extent).$1, 3);
      expect(desk.hasKeys, isTrue);

      // Typed on the second page, taken back to the first by the arrows.
      await desk.press(LogicalKeyboardKey.home);
      expect(t.extent, t.para.at[3]);
      await desk.press(LogicalKeyboardKey.arrowUp);
      await desk.press(LogicalKeyboardKey.arrowUp);
      expect(t.para.placeOf(t.extent).$1, 1);
      expect(session.caret!.$1, 0);
      await desk.press(LogicalKeyboardKey.end);
      await desk.press(LogicalKeyboardKey.arrowDown);
      expect(t.para.placeOf(t.extent).$1, 2);
      expect(session.caret!.$1, 1);

      // Words at its start push lines over, and the pages after make room.
      await desk.caretBefore('I have asked the people');
      await desk.type(
        'I have asked the miller\'s daughter, who is ninety and does not '
        'suffer questions gladly, and her sister, who is older and suffers '
        'them less. ',
      );
      expect(session.typing, same(t));
      expect(t.trouble, isNull);
      expect(t.para.text, t.want);
      expect(t.para.pages, [0, 0, 1, 1, 1, 1, 1]);
      expect(desk.steps, ['Changed text on page 1']);
      await desk.tap('typing-done');
      expect(session.typing, isNull);
      expect(find.textContaining('Not all of it'), findsNothing);
      await desk.tap('bar-undo');
      expect(await desk.everything(), before);
      expect(session.changed, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('the view goes to the next page with the caret', (
      tester,
    ) async {
      final shell = await openShell(tester, file: copyOf(tmp, 'pages.pdf'));
      final desk = _Desk(tester, shell);
      await desk.use(Tool.edit);
      final session = desk.session;
      bool seen() {
        final (page, (x0, y0, x1, y1)) = session.caret!;
        final view = tester.getRect(find.byKey(const ValueKey('pages')));
        return view.contains(desk.at(page, x0, y0)) &&
            view.contains(desk.at(page, x1, y1));
      }

      session.goTo(0, y: 250);
      await desk.settle();
      await desk.clickLine(0, 'Most of what follows');
      await desk.press(LogicalKeyboardKey.end);
      await desk.press(LogicalKeyboardKey.arrowDown);
      await desk.press(LogicalKeyboardKey.end);
      final t = desk.typing;
      expect((session.caret!.$1, t.para.placeOf(t.extent).$1), (0, 1));
      final list = tester
          .widget<ListView>(find.byKey(const ValueKey('pages')))
          .controller!;
      // As far up as it goes with the caret still in view.
      while (seen() && list.offset > 0) {
        list.jumpTo((list.offset - 10).clamp(0, double.infinity));
        await tester.pump();
      }
      final stood = list.offset;
      await desk.type(' of whom there are not many left in the town now');
      expect(session.caret!.$1, 1);
      expect(seen(), isTrue);
      expect(list.offset, greaterThan(stood));
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a drag selects from one page to the next', (tester) async {
      final desk = await open(tester, Tool.edit);
      final session = desk.session;
      await desk.clickLine(0, 'Most of what follows');
      final t = desk.typing;
      final first = (await session.model(0)).lines[t.para.lines[1]];
      final third = (await session.model(1)).lines[t.para.lines[2]];
      Offset middle(int page, PageLine l) {
        final b = l.quad.bounds;
        return desk.at(page, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      }

      final from = middle(0, first), to = middle(1, third);
      final hand = await tester.startGesture(
        from,
        kind: PointerDeviceKind.mouse,
      );
      await hand.moveBy((to - from) / 2);
      await hand.moveBy((to - from) / 2);
      await hand.up();
      await desk.settle();
      expect(session.typing, same(t));
      expect(t.para.placeOf(t.from).$1, 1);
      expect(t.para.placeOf(t.to).$1, 2);
      // What is typed takes the place of what is selected on both pages.
      final want = t.want.replaceRange(t.from, t.to, 'x');
      await desk.type('x');
      expect(t.want, want);
      expect(t.para.text, want);
      await desk.press(LogicalKeyboardKey.escape);
      expect(session.typing, isNull);
      expect(session.changed, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('where no room is left, the page keeps what there was room '
        'for and says so', (tester) async {
      final desk = await open(tester, Tool.edit, file: 'two-columns.pdf');
      final session = desk.session;
      final model = await session.model(0);
      final para = model.paras.firstWhere(
        (p) => p.text.startsWith('A no-U-turn trajectory'),
      );
      final b = model.lines[para.lines.first].quad.bounds;
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      final t = desk.typing;
      Future<void> put(String text) async {
        await tester.enterText(find.byKey(const ValueKey('page-typing')), text);
        await desk.settle();
      }

      final fits = '${t.original} And then it stops.';
      await put(fits);
      expect(t.trouble, isNull);
      final shown = await desk.everything();
      final more = List.filled(80, 'and it goes on and on and on').join(' ');
      await put('$fits $more');
      expect(t.trouble, contains('no room'));
      expect(t.want, '$fits $more');
      expect(t.para.text, fits);
      expect(await desk.everything(), shown);
      expect(
        desk.said('typing-note'),
        startsWith('The page does not show all of this yet. There is no room'),
      );
      // Finished like that, the person is told.
      await desk.tap('typing-done');
      expect(session.typing, isNull);
      expect(find.text('Not all of it is on the page'), findsOneWidget);
      expect(await desk.everything(), shown);
      expect(session.stepsStanding, 1);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what found no room is still wanted after the block is sized, '
        'and a save says that it is missing', (tester) async {
      final desk = await open(tester, Tool.edit, file: 'two-columns.pdf');
      final session = desk.session;
      final model = await session.model(0);
      final para = model.paras.firstWhere(
        (p) => p.text.startsWith('A no-U-turn trajectory'),
      );
      final b = model.lines[para.lines.first].quad.bounds;
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      final t = desk.typing;
      final fits = '${t.original} And then it stops.';
      final more = List.filled(80, 'and it goes on and on and on').join(' ');
      await tester.enterText(
        find.byKey(const ValueKey('page-typing')),
        '$fits $more',
      );
      await desk.settle();
      expect(desk.typing.trouble, contains('no room'));
      expect(desk.typing.para.text, isNot(contains('goes on and on')));
      // The hand makes the block narrower: no more room than before, but the
      // words that wait for some are not forgotten.
      final part = desk.typing.para.parts.first;
      expect(session.startShaping(desk.typing.para, 0), isTrue);
      session.shapeTo(right: part.box.right - 12);
      await session.endShaping();
      await desk.settle();
      expect(desk.typing.want, '$fits $more');
      expect(desk.typing.trouble, contains('no room'));
      expect(
        desk.said('typing-note'),
        startsWith('The page does not show all of this yet.'),
      );
      // Saved like that, nobody pressed Done: the person is told all the same.
      await desk.press(LogicalKeyboardKey.keyS, control: true);
      expect(session.typing, isNull);
      expect(
        find.textContaining('but not all that was typed is on the page'),
        findsOneWidget,
      );
      await closeShell(tester);
    }, variant: windows);

    testWidgets('where it is not told where the text stands, nothing is done '
        'by where it stood', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1, engine: _Silent());
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      await desk.caretBefore('had names');
      await desk.type('all ');
      expect(desk.typing.para.lines, isEmpty);
      // There is nothing to split; what is typed goes on the page all the same.
      await desk.press(LogicalKeyboardKey.enter);
      await desk.type('of them ');
      expect(
        desk.typing.want,
        text.replaceFirst('had names', 'all of them had names'),
      );
      expect(desk.steps, ['Changed text on page 2']);
      await desk.line(1, 'The boats all of them had names');
      await session.endTyping();
      await session.undo();
      await desk.settle();
      expect(await desk.everything(), before);
      // In another font, the typing ends with that step.
      await desk.clickLine(1, 'The boats had names');
      await session.restyle(size: 11);
      await desk.settle();
      expect(session.typing, isNull);
      expect(desk.steps, ['Changed the font on page 2']);
      await session.undo();
      await desk.settle();
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what an assistant changes on one page leaves the rest', (
      tester,
    ) async {
      final desk = await open(tester, Tool.read);
      final session = desk.session;
      final whole = await session.paragraph(0, 18);
      final part = (await session.model(1)).paras[1];
      await session.setParagraph(
        1,
        part.lines.first,
        part.text.replaceFirst('its hat on', 'its coat and hat on'),
        by: 'Claude',
      );
      await desk.settle();
      expect(
        (await session.paragraph(0, 18)).text,
        whole.text.replaceFirst('its hat on', 'its coat and hat on'),
      );
      expect(session.lastStep!.words, 'Changed text on page 2');
      expect(session.lastStep!.by, 'Claude');
      await closeShell(tester);
    }, variant: windows);
  });

  group('split and joined', () {
    testWidgets('Enter makes two of one, Backspace one of two', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      await desk.caretBefore('Of the men who rowed');
      await desk.press(LogicalKeyboardKey.enter);
      // The typing goes on at the start of the second.
      final second = desk.typing;
      expect(second.original, startsWith('Of the men who rowed'));
      expect((second.from, second.to), (0, 0));
      expect(desk.hasKeys, isTrue);
      expect(desk.field.controller.text, second.original);
      final top = await desk.line(1, 'Of the men who rowed');
      expect(top.quad.bounds.left, closeTo(62, 0.1));
      await desk.type('A');
      expect(desk.typing, same(second));
      expect(desk.typing.para.text, startsWith('AOf the men'));
      await desk.press(LogicalKeyboardKey.backspace);
      expect(desk.typing.want, second.original);

      await desk.press(LogicalKeyboardKey.backspace);
      final both = desk.typing;
      expect(both.original, text);
      expect(both.extent, text.indexOf('Of the men who rowed'));
      expect(desk.hasKeys, isTrue);
      expect(desk.steps.last, 'Joined two paragraphs on page 2');
      // Everything was left as it was found.
      await desk.tap('typing-done');
      while (session.canUndo) {
        await desk.tap('bar-undo');
      }
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Delete at the end takes the next one in; a key held down '
        'does not', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      await desk.clickLine(1, 'The river is not a large one');
      final river = desk.typing.original;
      final boats = (await desk.session.paragraph(
        1,
        (await desk.line(1, 'The boats had names')).line,
      )).text;
      desk.session.moveCaret(river.length, river.length);
      await desk.settle();
      // A key that repeats has come from taking letters out: it stops there.
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.delete);
      await desk.settle();
      expect(desk.typing.original, river);
      await desk.press(LogicalKeyboardKey.delete);
      expect(desk.typing.original, '$river $boats');
      expect(desk.typing.extent, river.length);
      expect(desk.steps, ['Joined two paragraphs on page 2']);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Ctrl Enter, and Enter at either end, finish', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      await desk.clickLine(1, 'The boats had names');
      await desk.caretBefore('Of the men who rowed');
      await desk.press(LogicalKeyboardKey.enter, control: true);
      expect(session.typing, isNull);
      expect(session.changed, isFalse);
      await desk.clickLine(1, 'The river is not a large one');
      desk.session.moveCaret(0, 0);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.enter);
      expect(session.typing, isNull);
      expect(session.changed, isFalse);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what is selected gives way to the break', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      final from = text.indexOf('Of the men who rowed');
      final to = text.indexOf('They were paid');
      desk.session.moveCaret(from, to);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.enter);
      expect(desk.typing.original, text.substring(to));
      final first = await desk.line(1, 'The boats had names');
      expect(
        (await desk.session.paragraph(1, first.line)).text,
        text.substring(0, from).trimRight(),
      );
      await closeShell(tester);
    }, variant: windows);

    testWidgets('what is typed while the engine splits is not lost', (
      tester,
    ) async {
      final engine = _Waiting()..op = 'split';
      final desk = await open(tester, Tool.edit, page: 1, engine: engine);
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      await desk.caretBefore('Of the men who rowed');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(desk.typing.busy, isTrue);
      await desk.type('And now, ', wait: false);
      // A key that would need to know where it is waits its turn out.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      engine.gate.complete();
      await desk.settle();
      final at = text.indexOf('Of the men who rowed');
      expect(desk.typing.original, text.substring(at));
      expect(desk.typing.want, 'And now, ${text.substring(at)}');
      expect(desk.typing.para.text, 'And now, ${text.substring(at)}');
      expect(desk.typing.extent, 'And now, '.length);
      expect(desk.steps, [
        'Split a paragraph on page 2',
        'Changed text on page 2',
      ]);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('from the bar under the pages', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      await desk.caretBefore('Of the men who rowed');
      await desk.tap('typing-paragraph');
      await desk.tap('paragraph-split');
      expect(desk.typing.original, startsWith('Of the men who rowed'));
      // The keys come back to the page.
      await desk.moment();
      expect(desk.hasKeys, isTrue);
      expect(desk.typing.held, isFalse);
      await desk.tap('typing-paragraph');
      await desk.tap('paragraph-join-before');
      await desk.moment();
      expect(desk.hasKeys, isTrue);
      expect(desk.typing.original, text);
      await desk.tap('typing-paragraph');
      await desk.tap('paragraph-join-after');
      expect(desk.typing.original, startsWith('$text He did not trust'));
      expect(session.stepsStanding, 3);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('two that cannot be one stay two, and why is said', (
      tester,
    ) async {
      final desk = await open(tester, Tool.edit, page: 2);
      await desk.clickLine(2, 'The sound of it');
      final t = desk.typing;
      desk.session.moveCaret(t.want.length, t.want.length);
      await desk.settle();
      await desk.press(LogicalKeyboardKey.delete);
      expect(
        find.textContaining(
          'These two are set in different sizes, so they stay two.',
        ),
        findsOneWidget,
      );
      expect(desk.session.typing, same(t));
      expect(desk.session.changed, isFalse);
      expect(desk.hasKeys, isTrue);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('a picked paragraph, from the line that is clicked', (
      tester,
    ) async {
      final desk = await open(tester, Tool.move, page: 1);
      final session = desk.session;
      await desk.clickLine(1, 'The boats had names');
      final para = desk.picked.para!;
      final fourth = (await session.model(1)).lines[para.lines[4]];
      final b = fourth.quad.bounds;
      await desk.click(1, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      expect(desk.picked.narrowed, isTrue);
      await desk.tap('block-split');
      // The second one is in hand, with a frame of its own.
      expect(desk.picked.whole, isTrue);
      expect(desk.picked.para!.text, para.text.substring(para.at[4]));
      expect(desk.picked.part, 0);
      expect(desk.steps, ['Split a paragraph on page 2']);
      await desk.tap('block-join');
      await desk.tap('block-join-before');
      expect(desk.picked.para!.text, para.text);
      expect(desk.steps.last, 'Joined two paragraphs on page 2');
      await closeShell(tester);
    }, variant: windows);
  });

  group('links and contents', () {
    testWidgets('lead to where the words are now, typed on or gone back', (
      tester,
    ) async {
      final desk = await open(tester, Tool.edit, file: 'links.pdf');
      final session = desk.session;
      await session.outline();
      (int, double) led(String title) {
        final o = session.outlineNow!.firstWhere((o) => o.title == title);
        return (o.page, o.y);
      }

      /// Where the last line of the file that starts with [words] stands: the
      /// ones before it are in the paper's own list of its parts.
      Future<(int, double)> stands(String words) async {
        var at = (-1, 0.0);
        for (var page = 0; page < session.pageCount; page++) {
          for (final l in (await session.model(page)).lines) {
            if (l.text.startsWith(words)) at = (page, l.quad.bounds.top);
          }
        }
        return at;
      }

      Future<void> right() async {
        for (final o in session.outlineNow!) {
          final (page, y) = await stands(o.title);
          expect(o.page, page, reason: o.title);
          expect(y - o.y, inInclusiveRange(0, 16), reason: o.title);
        }
      }

      final before = [for (final o in session.outlineNow!) led(o.title)];
      await right();
      await desk.clickLine(0, 'We went to look');
      final t = desk.typing;
      await tester.enterText(
        find.byKey(const ValueKey('page-typing')),
        t.original.replaceFirst(
          'a clock and',
          'a clock and ${List.filled(6, 'a lamp and a chair and a bed').join(' and ')} and',
        ),
      );
      await desk.settle();
      expect(session.typing, isNotNull);
      expect(led('2 The river'), isNot(before[1]));
      await right();

      // The citation is where its words are, and leads to the clerk's entry.
      await desk.tap('typing-done');
      await desk.use(Tool.read);
      final (page, _) = await stands('It is not the wheel');
      session.goTo(page);
      await desk.settle();
      final line = await desk.line(page, 'It is not the wheel');
      final box = line.quad.bounds, from = line.text.indexOf('[2]');
      expect(from, isNonNegative);
      await desk.click(
        page,
        box.left + (line.carets[from] + line.carets[from + 3]) / 2,
        (box.top + box.bottom) / 2,
      );
      final (list, y) = await stands('The town clerk');
      expect(session.page, list);
      expect(session.jump.value!.page, list);
      expect(y - session.jump.value!.y!, inInclusiveRange(0, 16));

      await session.undo();
      await desk.settle();
      expect([for (final o in session.outlineNow!) led(o.title)], before);
      await closeShell(tester);
    }, variant: windows);
  });

  group('the way back', () {
    testWidgets('"Put it back" puts it back, by mouse', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The boats had names');
      await desk.caretBefore('had names');
      await desk.type('never ');
      expect(session.changed, isTrue);
      await desk.tap('typing-undo');
      expect(session.typing, isNull);
      expect(session.changed, isFalse);
      expect(await desk.everything(), before);
      await closeShell(tester);
    }, variant: windows);

    testWidgets('Ctrl Z goes back by words, then by steps, and the typing '
        'goes on', (tester) async {
      final desk = await open(tester, Tool.edit, page: 1);
      final session = desk.session;
      final before = await desk.everything();
      await desk.clickLine(1, 'The river is not a large one');
      await desk.clickLine(1, 'The boats had names');
      final text = desk.typing.original;
      await desk.caretBefore('Of the men who rowed');
      await desk.press(LogicalKeyboardKey.enter);
      final second = desk.typing.original;
      await desk.type('So it was. ');
      expect(desk.typing.want, 'So it was. $second');
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      expect(desk.typing.want, 'So it $second');
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      expect(desk.typing.want, second);
      expect(desk.steps, ['Split a paragraph on page 2']);
      await desk.press(LogicalKeyboardKey.keyY, command: true);
      expect(desk.typing.want, 'So $second');
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      // Nothing typed is left: the split itself goes back.
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      expect(session.stepsStanding, 0);
      expect(desk.typing.want, text);
      expect(desk.typing.extent, text.indexOf('Of the men who rowed'));
      expect(desk.hasKeys, isTrue);
      expect(await desk.everything(), before);
      // Nor does another paragraph's text come back into this one.
      await desk.press(LogicalKeyboardKey.keyZ, control: true);
      expect(desk.typing.want, text);
      expect(await desk.everything(), before);
      // And on again.
      await desk.press(LogicalKeyboardKey.keyY, command: true);
      expect(desk.typing.want, second);
      expect(desk.steps, ['Split a paragraph on page 2']);
      await closeShell(tester);
    }, variant: windows);
  });
}
