// What a person puts over a file, or beside it, without changing its text:
// comments, bookmarks and entries of the contents.
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/bookmarks.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/view_state.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('palimpsest-marks'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<void> rightClick(Desk desk, Offset at) async {
    await desk.tester.tapAt(
      at,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await desk.settle();
  }

  /// Drags over the line of page 0 that starts with [words].
  Future<Box> dragOver(Desk desk, String words) async {
    final b = (await desk.line(0, words)).quad.bounds;
    final y = (b.top + b.bottom) / 2;
    await desk.drag(desk.at(0, b.left + 1, y), b.right - b.left - 2, 0);
    return b;
  }

  group('comments', () {
    testWidgets('words are highlighted, and said something about', (
      tester,
    ) async {
      final path = copyOf(tmp, 'journal.pdf');
      final desk = await openDesk(tester, path, Tool.read);
      final s = desk.session;
      final b = await dragOver(desk, 'level of the water');
      expect(s.picked, isA<PickedText>());
      await desk.tap('selection-comment');
      final made = (s.picked! as PickedComment).comment;
      expect(made.words, startsWith('level of the water'));
      expect(made.box.top, closeTo(b.top, 2));
      expect(desk.steps, ['Highlighted text on page 1']);
      await tester.enterText(
        find.byKey(const ValueKey('comment-text')),
        'Is it?',
      );
      expect(s.changed, isTrue);
      // It is kept when they go on to something else.
      await desk.click(0, 20, 20);
      expect(s.picked, isNull);
      expect(s.commentsNow(0).single.text, 'Is it?');
      expect(desk.steps.last, 'Changed a comment on page 1');

      // A click on it opens it again; another colour, then gone and back.
      await desk.click(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      expect((s.picked! as PickedComment).draft, 'Is it?');
      await desk.tap('comment-color-Blue');
      expect(s.commentsNow(0).single.color!.$3, closeTo(0.95, 0.01));
      expect(s.picked, isA<PickedComment>());
      await desk.tap('comment-remove');
      expect(s.commentsNow(0), isEmpty);
      expect(s.picked, isNull);
      await s.undo();
      await desk.settle();
      expect(s.commentsNow(0).single.text, 'Is it?');
      await closeShell(tester);
    });

    testWidgets('what is being written is saved with the file', (tester) async {
      final path = copyOf(tmp, 'journal.pdf');
      final desk = await openDesk(tester, path, Tool.read);
      await dragOver(desk, 'level of the water');
      await desk.tap('selection-comment');
      await tester.enterText(
        find.byKey(const ValueKey('comment-text')),
        'Not yet kept',
      );
      await desk.press(LogicalKeyboardKey.keyS, command: true);
      expect(desk.session.changed, isFalse);
      final engine = DirectEngine();
      final again = await DocSession.open(engine, path);
      await again.comments();
      expect(again.allCommentsNow!.single.text, 'Not yet kept');
      again.dispose();
      await closeShell(tester);
    });

    testWidgets('with a marker in hand each drag marks some', (tester) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.edit,
      );
      final s = desk.session;
      await desk.tap('bar-comment');
      await desk.tap('comment-underline');
      expect(s.placing, isA<PlacingMark>());
      await dragOver(desk, 'level of the water');
      await dragOver(desk, 'with the rain');
      expect(s.commentsNow(0).map((c) => c.kind), ['underline', 'underline']);
      expect(s.placing, isA<PlacingMark>());
      expect(s.typing, isNull);
      await desk.tap('placing-cancel');
      expect(s.placing, isNull);
      await closeShell(tester);
    });

    testWidgets('words being typed can be marked, and the typing goes on', (
      tester,
    ) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.edit,
      );
      final s = desk.session;
      await desk.clickLine(0, 'level of the water');
      final at = desk.typing.want.indexOf('level of');
      s.moveCaret(at, at + 'level of'.length);
      await desk.settle();
      await s.mark('highlight');
      await desk.settle();
      expect(s.typing, isNotNull);
      expect(s.commentsNow(0).single.words, 'level of');
      // More words before it take the mark along.
      final before = s.commentsNow(0).single.box.left;
      s.moveCaret(at, at);
      await desk.settle();
      await desk.type('so ');
      await s.endTyping();
      await desk.settle();
      final now = s.commentsNow(0).single;
      expect(now.words, 'level of');
      expect(now.box.left, greaterThan(before + 5));
      await closeShell(tester);
    });

    testWidgets('a note goes where the click is, and can be dragged', (
      tester,
    ) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.read,
      );
      final s = desk.session;
      await desk.tap('bar-comment');
      await desk.tap('comment-note');
      await desk.click(0, 500, 400);
      expect(s.placing, isNull);
      final note = (s.picked! as PickedComment).comment;
      expect(note.kind, 'note');
      expect((note.box.left + note.box.right) / 2, closeTo(500, 1));
      await tester.enterText(
        find.byKey(const ValueKey('comment-text')),
        'Ask Ann',
      );
      await desk.tap('comment-done');
      await desk.drag(desk.at(0, 500, 400), -40, 60);
      final now = s.commentsNow(0).single;
      expect(now.box.top - note.box.top, closeTo(60, 1));
      expect(now.box.left - note.box.left, closeTo(-40, 1));
      expect(now.text, 'Ask Ann');

      // What it says shows while the pointer is over it.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.moveTo(desk.at(0, 100, 700));
      await tester.pump();
      expect(find.byKey(const ValueKey('comment-card')), findsNothing);
      await mouse.moveTo(desk.at(0, 460, 460));
      await desk.settle();
      expect(find.byKey(const ValueKey('comment-card')), findsOneWidget);
      expect(find.text('Ask Ann'), findsOneWidget);
      await desk.click(0, 460, 460);
      expect(s.picked, isA<PickedComment>());
      await desk.press(LogicalKeyboardKey.delete);
      expect(s.commentsNow(0), isEmpty);
      await closeShell(tester);
    });

    testWidgets('are listed page by page, and lead there', (tester) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.read,
      );
      final s = desk.session;
      await desk.tap('side-view-SideView.comments');
      expect(find.textContaining('Nobody has commented'), findsOneWidget);
      await s.putNote(1, 100, 300);
      (s.picked! as PickedComment).draft = 'On the second';
      s.pick(null);
      await desk.settle();
      await dragOver(desk, 'level of the water');
      await desk.press(LogicalKeyboardKey.escape);
      await desk.settle();
      s.pick(null);
      await desk.settle();
      expect(find.text('On the second'), findsOneWidget);
      s.goTo(0);
      await desk.settle();
      await tester.tap(find.text('On the second'));
      await desk.settle();
      expect((s.picked! as PickedComment).comment.page, 1);
      expect(find.byKey(const ValueKey('comment-panel')), findsOneWidget);
      await closeShell(tester);
    });

    testWidgets('carry the name the settings give, and none before', (
      tester,
    ) async {
      final settings = AppSettings.memory();
      final shell = await openShell(
        tester,
        file: copyOf(tmp, 'journal.pdf'),
        settings: settings,
      );
      final desk = Desk(tester, shell);
      await dragOver(desk, 'level of the water');
      await desk.tap('selection-highlight');
      settings.author = ' Ann ';
      await dragOver(desk, 'with the rain');
      await desk.tap('selection-strike');
      expect(desk.session.commentsNow(0).map((c) => c.says.author), [
        '',
        'Ann',
      ]);
      await closeShell(tester);
    });

    testWidgets('a right click offers them on the words selected', (
      tester,
    ) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.read,
      );
      final b = await dragOver(desk, 'level of the water');
      final at = desk.at(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
      await rightClick(desk, at);
      expect(find.byKey(const ValueKey('text-copy')), findsOneWidget);
      await desk.tap('text-strike');
      expect(desk.session.commentsNow(0).single.kind, 'strike');
      // And on the comment itself.
      desk.session.pick(null);
      await desk.settle();
      await rightClick(desk, at);
      await desk.tap('comment-delete');
      expect(desk.session.commentsNow(0), isEmpty);
      await closeShell(tester);
    });
  });

  group('the contents', () {
    List<String> told(DocSession s) {
      final out = <String>[];
      void add(List<OutlineItem> items, String by) {
        for (final o in items) {
          out.add('$by${o.title} ${o.page + 1}');
          add(o.children, '$by-');
        }
      }

      add(s.outlineNow ?? const [], '');
      return out;
    }

    testWidgets('take the words selected, and are set in order', (
      tester,
    ) async {
      final desk = await openDesk(
        tester,
        copyOf(tmp, 'journal.pdf'),
        Tool.read,
      );
      final s = desk.session;
      final b = await dragOver(desk, 'level of the water');
      await rightClick(
        desk,
        desk.at(0, (b.left + b.right) / 2, (b.top + b.bottom) / 2),
      );
      await desk.tap('text-entry');
      await tester.enterText(find.byKey(const ValueKey('prompt-field')), 'Two');
      await desk.tap('prompt-ok');
      expect(told(s), ['Two 1']);
      expect(s.outlineNow!.single.y, closeTo(b.top - 2, 1));
      // The place in view, by the words there: before the other one.
      await desk.tap('contents-add');
      expect(
        tester
            .widget<TextBox>(find.byKey(const ValueKey('prompt-field')))
            .controller!
            .text,
        isNotEmpty,
      );
      await tester.enterText(find.byKey(const ValueKey('prompt-field')), 'One');
      await desk.tap('prompt-ok');
      expect(told(s), ['One 1', 'Two 1']);

      Future<void> choose(String entry, String what) async {
        await tester.tapAt(
          tester.getCenter(find.text(entry)),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryButton,
        );
        await desk.settle();
        await desk.tap(what);
      }

      await choose('Two', 'entry-inward');
      expect(told(s), ['One 1', '-Two 1']);
      await choose('Two', 'entry-outward');
      await choose('Two', 'entry-up');
      expect(told(s), ['Two 1', 'One 1']);
      await choose('One', 'entry-rename');
      await tester.enterText(
        find.byKey(const ValueKey('prompt-field')),
        'Three',
      );
      await desk.tap('prompt-ok');
      expect(told(s), ['Two 1', 'Three 1']);
      await choose('Two', 'entry-remove');
      expect(told(s), ['Three 1']);
      await s.undo();
      await desk.settle();
      expect(told(s), ['Two 1', 'Three 1']);
      expect(desk.steps.first, 'Added to the contents');
      await closeShell(tester);
    });

    testWidgets('show where the pages are, and close what is under one', (
      tester,
    ) async {
      final shell = await openShell(tester, file: copyOf(tmp, 'journal.pdf'));
      final desk = Desk(tester, shell);
      final s = desk.session;
      await s.addEntry('One', 0, 100);
      await s.addEntry('Within one', 1, 50);
      await s.moveEntry(s.outlineNow!.last, EntryMove.inward);
      await desk.tap('side-view-SideView.contents');
      final outline = s.outlineNow!;
      final with_ = outline.firstWhere((o) => o.children.isNotEmpty);
      final under = with_.children.first;
      expect(find.text(under.title), findsWidgets);
      final row = find.byKey(ValueKey('entry-${with_.entry}'));
      await tester.tap(
        find.descendant(of: row, matching: find.byType(Icon)).first,
      );
      await desk.settle();
      expect(find.byKey(ValueKey('entry-${under.entry}')), findsNothing);
      await closeShell(tester);
    });
  });

  testWidgets('the bar over the pages fits a narrow window', (tester) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'journal.pdf'));
    for (var wide = 1200.0; wide >= 560; wide -= 20) {
      tester.view.physicalSize = Size(wide, 700);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$wide');
    }
    tester.view.physicalSize = const Size(880, 700);
    await tester.pumpAndSettle();
    await Desk(tester, shell).tap('bar-comment');
    expect(find.byKey(const ValueKey('comment-note')), findsOneWidget);
    await closeShell(tester);
  });

  testWidgets('what can be done with a thing fits a narrow window', (
    tester,
  ) async {
    final shell = await openShell(tester, file: copyOf(tmp, 'book.pdf'));
    final desk = Desk(tester, shell);
    final s = desk.session;
    // On glass the sidebar stays beside the pages, and a Mac's window goes no
    // further down than 720.
    final mac = testLook.floats;
    Future<void> fits(String what) async {
      for (final wide in [
        1200.0,
        900.0,
        860.0,
        if (mac) 720.0 else 700.0,
        if (!mac) 560.0,
      ]) {
        tester.view.physicalSize = Size(wide, 700);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$what in $wide');
        // Its words are not pressed into a column either.
        expect(
          tester.getSize(find.byKey(const ValueKey('picked-panel'))).height,
          lessThan(mac ? 250 : 200),
          reason: '$what in $wide',
        );
      }
      tester.view.physicalSize = const Size(1200, 700);
      await tester.pumpAndSettle();
    }

    final model = await s.model(0);
    final words = model.lines.firstWhere((l) => l.text.length > 20);
    s.pick(PickedText(0, [words.quad], words.text));
    await tester.pumpAndSettle();
    await fits('words');
    s.tool = Tool.edit;
    await tester.pumpAndSettle();
    final picture = model.drawings.firstWhere((d) => d.isImage);
    s.pick(PickedDrawing(0, picture));
    await tester.pumpAndSettle();
    await fits('a picture');
    s.pick(PickedBlock.of(model, words));
    await tester.pumpAndSettle();
    await fits('a paragraph');
    await desk.press(LogicalKeyboardKey.keyA, command: true);
    expect(s.picked, isA<PickedSeveral>());
    await fits('all of the page');
    await closeShell(tester);
  });

  group('bookmarks', () {
    testWidgets('are kept beside the settings and not in the file', (
      tester,
    ) async {
      final path = copyOf(tmp, 'journal.pdf');
      final settings = AppSettings.load(p.join(tmp.path, 'set', 'here.json'));
      final shell = await openShell(tester, file: path, settings: settings);
      final desk = Desk(tester, shell);
      final s = desk.session;
      await desk.press(LogicalKeyboardKey.keyD, command: true);
      expect(s.bookmarks.single.name, 'Page 1');
      expect(s.changed, isFalse);
      final b = (await desk.line(0, 'level of the water')).quad.bounds;
      await rightClick(desk, desk.at(0, b.left + 5, b.top + 2));
      await desk.tap('place-bookmark');
      expect(find.text('Page 1 is bookmarked'), findsOneWidget);
      expect(s.bookmarks.map((m) => m.name), [
        'Page 1',
        startsWith('level of the water'),
      ]);
      // Off again by the same key; the other one stays.
      await desk.press(LogicalKeyboardKey.keyD, command: true);
      expect(s.bookmarks, hasLength(1));
      await closeShell(tester);

      // Another window, and another place for the file.
      final store = BookmarkStore(settings.bookmarks.path);
      expect(store.of(path, s.info.id), hasLength(1));
      final again = await openShell(
        tester,
        file: path,
        settings: AppSettings.load(settings.path),
      );
      expect(sessionOf(again).bookmarks, hasLength(1));
      await Desk(tester, again).tap('side-view-${SideView.bookmarks}');
      expect(find.textContaining('level of the water'), findsOneWidget);
      await closeShell(tester);
    });

    test('are found again when the file was moved', () {
      final store = BookmarkStore(p.join(tmp.path, 'b.json'));
      final a = File(p.join(tmp.path, 'a.pdf'))..writeAsStringSync('x');
      final b = p.join(tmp.path, 'b.pdf');
      store.keep(a.path, 'abc', const [Bookmark(2, 'Here', 40)]);
      // A copy beside it has its own.
      expect(store.of(b, 'abc'), isEmpty);
      a.renameSync(b);
      expect(store.of(b, 'abc').single.y, 40);
      expect(store.of(b, 'other'), isEmpty);
      store.keep(b, 'abc', const []);
      expect(store.of(b, 'abc'), isEmpty);
    });
  });
}
