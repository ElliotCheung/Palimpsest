/// What is round the pages and belongs to the system: the title of the window,
/// its place, files dropped on it, the full screen, and a Mac's menu bar. The
/// runners themselves are tried by the checks that start the built app.
library;

import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/desktop.dart';
import 'package:palimpsest/findings.dart';
import 'package:palimpsest/host.dart';
import 'package:palimpsest/main.dart' show launchFile;
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/keys.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

const _windows = TargetPlatform.windows,
    _linux = TargetPlatform.linux,
    _mac = TargetPlatform.macOS;

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('palimpsest-desktop'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('a file named to the program is the one that opens', () {
    expect(launchFile(['/a/b.pdf']), '/a/b.pdf');
    expect(launchFile(['--open', '/a/b.pdf']), '/a/b.pdf');
    // From another window of a Mac's.
    expect(launchFile(['--beside', '/a/b.pdf']), '/a/b.pdf');
    expect(launchFile([]), isNull);
  });

  group('the title', () {
    test('names the file as each system does', () {
      final file = p.join('home', 'a', 'Report.pdf');
      const none = WindowTitle(null);
      final kept = WindowTitle(file),
          changed = WindowTitle(file, changed: true);
      expect(none.on(_windows), 'Palimpsest');
      expect(kept.on(_windows), 'Report.pdf - Palimpsest');
      expect(changed.on(_windows), '*Report.pdf - Palimpsest');
      expect(changed.on(_linux), '*Report.pdf — Palimpsest');
      // A Mac has a mark of its own for it, on the button that closes.
      expect(changed.on(_mac), 'Report.pdf');
    });

    test('says the folder short for one at home', () {
      final home = p.join(p.separator, 'home', 'a');
      String folder(String file) => WindowTitle(file).folder({'HOME': home});
      expect(folder(p.join(home, 'x.pdf')), '~');
      expect(folder(p.join(home, 'Papers', 'x.pdf')), p.join('~', 'Papers'));
      final other = p.join(p.separator, 'mnt', 'x');
      expect(folder(p.join(other, 'x.pdf')), other);
    });

    for (final system in systems) {
      testOn(system, 'follows the file and its changes', (tester) async {
        final around = Around(tester);
        Map<Object?, Object?> title() => around.last('title')! as Map;
        final file = copyOf(tmp, 'book.pdf');
        final shell = await openShell(tester, desktop: around.desktop);
        expect(title()['title'], 'Palimpsest');
        expect(title()['path'], isNull);
        await around.says('drop', {
          'files': [file],
          'x': 10.0,
          'y': 10.0,
        });
        expect(title()['title'], contains(p.basename(file)));
        expect(title()['path'], file);
        expect(title()['changed'], isFalse);
        sessionOf(shell).tool = Tool.edit;
        await tester.pumpAndSettle();
        await Desk(tester, shell).pickLine(0, 'The quick');
        await pressKey(tester, LogicalKeyboardKey.delete);
        expect(title()['changed'], isTrue);
        await sessionOf(shell).undo();
        await tester.pumpAndSettle();
        await closeShell(tester);
      });
    }
  });

  group('the place of the window', () {
    testWidgets('is kept from one start to the next', (tester) async {
      final file = p.join(tmp.path, 'settings', 'window.json');
      final first = Around(tester, places: file);
      await first.desktop.restore();
      expect(first.times('place'), 0);
      const place = {
        'left': 40,
        'top': 60,
        'width': 1200,
        'height': 800,
        'maximized': true,
      };
      await first.says('placed', place);
      final next = Around(tester, places: file);
      await next.desktop.restore();
      expect(next.last('place'), place);
    });

    test('is none for a file that says something else', () {
      final file = File(p.join(tmp.path, 'window.json'));
      final places = WindowPlaces(file.path);
      expect(places.read(), isNull);
      for (final broken in ['', '[]', '{"width": 3, "height": 900}', '{"x"']) {
        file.writeAsStringSync(broken);
        expect(places.read(), isNull, reason: broken);
      }
    });
  });

  group('files from outside', () {
    testWidgets('a PDF that is let go over the window opens', (tester) async {
      final around = Around(tester);
      final shell = await openShell(tester, desktop: around.desktop);
      await around.says('dropping', true);
      expect(find.byKey(const ValueKey('drop-place')), findsOneWidget);
      await around.says('dropping', false);
      expect(find.byKey(const ValueKey('drop-place')), findsNothing);
      await around.says('drop', {
        'files': [data('red.png'), data('book.pdf'), data('pages.pdf')],
        'x': 700.0,
        'y': 400.0,
      });
      expect(sessionOf(shell).name, 'book.pdf');
      expect(find.textContaining('A window shows one file'), findsOneWidget);
      await closeShell(tester);
    });

    testWidgets('a picture is put on the page where it is let go', (
      tester,
    ) async {
      final around = Around(tester);
      final file = copyOf(tmp, 'book.pdf');
      final shell = await openShell(
        tester,
        file: file,
        desktop: around.desktop,
      );
      final desk = Desk(tester, shell), session = sessionOf(shell);
      final was = (await session.model(0)).drawings.length;
      final at = desk.at(0, 200, 300);
      await around.says('drop', {
        'files': [data('red.png')],
        'x': at.dx,
        'y': at.dy,
      });
      expect(session.tool, Tool.edit);
      final drawings = (await session.model(0)).drawings;
      expect(drawings, hasLength(was + 1));
      expect(drawings.any((d) => d.quad.contains(200, 300)), isTrue);
      // Beside the page the next click says where.
      await around.says('drop', {
        'files': [data('red.png')],
        'x': 1590.0,
        'y': 500.0,
      });
      expect(session.placing, isA<PlacingPicture>());
      await closeShell(tester);
    });

    testWidgets('nothing is taken while a question waits', (tester) async {
      final around = Around(tester);
      final shell = await openShell(
        tester,
        file: data('book.pdf'),
        desktop: around.desktop,
      );
      await pressKey(tester, LogicalKeyboardKey.f1);
      await around.says('drop', {
        'files': [data('pages.pdf')],
        'x': 700.0,
        'y': 400.0,
      });
      expect(sessionOf(shell).name, 'book.pdf');
      await closeShell(tester);
    });

    testOn(_mac, 'what Finder hands over opens here, or beside', (
      tester,
    ) async {
      final around = Around(tester);
      final book = data('book.pdf'), pages = data('pages.pdf');
      // It was there before the window was.
      around.answers['ready'] = [book, pages];
      final shell = await openShell(tester, desktop: around.desktop);
      expect(sessionOf(shell).name, 'book.pdf');
      expect(around.last('openBeside'), pages);
      // The file that is open already is in view already.
      await around.says('open', [book]);
      expect(around.times('openBeside'), 1);
      await closeShell(tester);
    });

    testWidgets('the system is told of the files that were open', (
      tester,
    ) async {
      final around = Around(tester);
      final settings = AppSettings.memory();
      final shell = await openShell(
        tester,
        settings: settings,
        desktop: around.desktop,
      );
      expect(around.last('recent'), {'files': <String>[]});
      final file = copyOf(tmp, 'book.pdf');
      await around.says('drop', {
        'files': [file],
        'x': 0.0,
        'y': 0.0,
      });
      expect(sessionOf(shell).path, file);
      expect(around.last('recent'), {
        'files': [file],
        'opened': file,
        'gone': <String>[],
      });
      settings.forget(file);
      expect((around.last('recent')! as Map)['gone'], [file]);
      await closeShell(tester);
    });

    testWidgets('and shows one where it lies', (tester) async {
      final around = Around(tester);
      await openShell(tester, file: data('book.pdf'), desktop: around.desktop);
      await pressKey(tester, LogicalKeyboardKey.keyK, command: true);
      await tester.enterText(find.byType(EditableText).last, 'reveal');
      await tester.pumpAndSettle();
      await tester.tap(find.text(showInFolderWords));
      await tester.pumpAndSettle();
      expect(around.last('reveal'), data('book.pdf'));
      await closeShell(tester);
    });
  });

  group('the whole screen', () {
    for (final system in [_windows, _linux]) {
      testOn(system, 'F11 fills it, and Escape leaves it last', (tester) async {
        final around = Around(tester);
        final shell = await openShell(
          tester,
          file: data('book.pdf'),
          desktop: around.desktop,
        );
        await pressKey(tester, LogicalKeyboardKey.f11);
        expect(around.last('fullScreen'), isTrue);
        await around.says('fullScreen', true);
        await pressKey(tester, LogicalKeyboardKey.keyF, command: true);
        expect(find.byKey(const ValueKey('find-field')), findsOneWidget);
        await pressKey(tester, LogicalKeyboardKey.escape);
        expect(find.byKey(const ValueKey('find-field')), findsNothing);
        expect(around.times('fullScreen'), 1);
        await pressKey(tester, LogicalKeyboardKey.escape);
        expect(around.last('fullScreen'), isFalse);
        await around.says('fullScreen', false);
        // Then it lets go of what is picked, as ever, and asks for nothing.
        await pressKey(tester, LogicalKeyboardKey.escape);
        expect(around.times('fullScreen'), 2);
        expect(shell.session, isNotNull);
        await closeShell(tester);
      });
    }
  });

  group('the hands', () {
    double width(WidgetTester tester) =>
        tester.getSize(find.byKey(const ValueKey('page-0'))).width;

    /// Where [at] is on the first page, as parts of its size.
    Offset on(WidgetTester tester, Offset at) {
      final page = tester.getRect(find.byKey(const ValueKey('page-0')));
      return Offset(
        (at.dx - page.left) / page.width,
        (at.dy - page.top) / page.height,
      );
    }

    for (final system in systems) {
      testOn(system, 'two fingers make the pages larger about the pointer', (
        tester,
      ) async {
        final shell = await openShell(tester, file: data('pages.pdf'));
        final page = tester.getRect(find.byKey(const ValueKey('page-0')));
        final at = page.topLeft + Offset(page.width * .8, page.height * .4);
        final was = width(tester), there = on(tester, at);
        final hand = TestPointer(7, PointerDeviceKind.trackpad);
        Future<void> pinch(double scale) async {
          await tester.sendEventToBinding(hand.panZoomUpdate(at, scale: scale));
          // Seen at once: never a frame with the new size in the old place.
          await tester.pump();
        }

        await tester.sendEventToBinding(hand.panZoomStart(at));
        // Fingers that scroll are not quite the same way apart.
        await pinch(1.01);
        expect(width(tester), was);
        // Where it is a pinch it starts from the size there is, with no jump.
        await pinch(1.04);
        expect(width(tester), closeTo(was, 1));
        for (final scale in [1.1, 1.3, 1.6, 2.0]) {
          await pinch(scale);
          expect(width(tester), closeTo(was * scale / 1.04, 1));
          expect(on(tester, at).dy, closeTo(there.dy, .005));
        }
        // Once it is wider than the window, across too.
        await pinch(3.6);
        final across = on(tester, at).dx;
        for (final scale in [4.0, 4.6]) {
          await pinch(scale);
          expect(on(tester, at).dx, closeTo(across, .005));
          expect(on(tester, at).dy, closeTo(there.dy, .005));
        }
        await tester.sendEventToBinding(hand.panZoomEnd());
        await tester.pumpAndSettle();
        expect(width(tester), closeTo(was * 4.6 / 1.04, 1));
        expect(on(tester, at).dy, closeTo(there.dy, .005));
        expect(sessionOf(shell).page, 0);
        await closeShell(tester);
      });

      testOn(system, 'the wheel does so with the command key', (tester) async {
        await openShell(tester, file: data('pages.pdf'));
        final page = tester.getRect(find.byKey(const ValueKey('page-0')));
        final at = page.topLeft + Offset(page.width * .3, page.height * .5);
        final was = width(tester), there = on(tester, at);
        final wheel = TestPointer(8, PointerDeviceKind.mouse)..hover(at);
        await tester.sendKeyDownEvent(commandKey);
        for (var i = 0; i < 5; i++) {
          await tester.sendEventToBinding(wheel.scroll(const Offset(0, -20)));
          await tester.pump();
        }
        await tester.sendKeyUpEvent(commandKey);
        await tester.pumpAndSettle();
        expect(width(tester), closeTo(was * 1.61, was * .01));
        expect(on(tester, at).dy, closeTo(there.dy, .005));
        await closeShell(tester);
      });

      testOn(system, 'the buttons at the side of a mouse go back and on', (
        tester,
      ) async {
        final desk = await openDesk(tester, data('links.pdf'), Tool.read);
        double at() => tester
            .widget<ListView>(find.byKey(const ValueKey('pages')))
            .controller!
            .offset;
        Future<void> side(int button) async {
          final hand = await tester.startGesture(
            const Offset(900, 500),
            kind: PointerDeviceKind.mouse,
            buttons: button,
          );
          await hand.up();
          await tester.pumpAndSettle();
        }

        await desk.click(0, 70, 133);
        final there = at();
        expect(there, greaterThan(200));
        await side(kBackMouseButton);
        expect(at(), closeTo(0, 30));
        await side(kForwardMouseButton);
        expect(at(), closeTo(there, 30));
        await closeShell(tester);
      });
    }
  });

  group("a Mac's menu bar", () {
    test('takes the keys as AppKit has them', () {
      String key(String keys) {
        final (:key, :held) = macKey(keys);
        return '${held.join(' ')} $key';
      }

      expect(key('Ctrl Shift S'), 'command shift s');
      expect(key('Alt Ctrl G'), 'option command g');
      expect(key('Ctrl Up'), 'command \u{F700}');
      expect(key('Ctrl −'), 'command -');
      expect(key('F2'), ' \u{F705}');
    });

    testOn(_mac, 'offers what can be done now', (tester) async {
      final around = Around(tester);
      final shell = await openShell(tester, desktop: around.desktop);
      expect(around.offers('open'), isTrue);
      for (final id in ['save', 'undo', 'copy', 'find', 'larger', 'note']) {
        expect(around.offers(id), isFalse, reason: id);
      }
      final file = copyOf(tmp, 'pages.pdf');
      await around.says('open', [file]);
      final session = sessionOf(shell);
      expect(around.offers('find'), isTrue);
      expect(around.offers('save'), isFalse);
      expect(around.offers('add-text'), isTrue);
      expect(around.offers('previous-page'), isTrue);
      expect(around.menu['recent-0']!['title'], p.basename(file));
      expect(around.menu['edit']!['checked'], isNull);
      await around.says('menu', 'edit');
      expect(session.tool, Tool.edit);
      expect(around.menu['edit']!['checked'], isTrue);
      await around.says('menu', 'next-page');
      expect(session.page, 1);
      await around.says('menu', 'side-contents');
      expect(around.menu['side-contents']!['checked'], isTrue);
      expect(around.menu['sidebar']!['title'], 'Hide Sidebar');
      await around.says('menu', 'sidebar');
      expect(around.menu['sidebar']!['title'], 'Show Sidebar');
      // What an assistant took out is listed once there is something.
      expect(around.menu.containsKey('side-extracted'), isFalse);
      session.addFinding(
        Finding(id: 'f1', by: 'Claude Code', title: 'Notes', text: 'One'),
      );
      await tester.pumpAndSettle();
      await around.says('menu', 'side-extracted');
      expect(around.menu['side-extracted']!['checked'], isTrue);
      await around.says('menu', 'close');
      expect(shell.session, isNull);
      expect(around.menu.containsKey('close'), isFalse);
      await closeShell(tester);
    });

    testOn(_mac, 'offers nothing that would go on behind a question', (
      tester,
    ) async {
      final around = Around(tester);
      await openShell(tester, file: data('book.pdf'), desktop: around.desktop);
      expect(around.offers('close'), isTrue);
      await around.says('menu', 'shortcuts');
      expect(find.text('Keyboard shortcuts'), findsOneWidget);
      for (final id in ['open', 'close', 'settings', 'save-copy', 'search']) {
        expect(around.offers(id), isFalse, reason: id);
      }
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(around.offers('close'), isTrue);
      await closeShell(tester);
    });

    testOn(_mac, 'Edit is for the field that is typed in', (tester) async {
      final around = Around(tester);
      final clip = Clip(tester);
      await openShell(tester, file: data('book.pdf'), desktop: around.desktop);
      expect(around.offers('copy'), isFalse);
      await around.says('menu', 'find');
      final field = find.byKey(const ValueKey('find-field'));
      await tester.enterText(field, 'Chapter');
      await tester.pumpAndSettle();
      expect(around.offers('copy'), isTrue);
      await around.says('menu', 'select-all');
      await around.says('menu', 'cut');
      expect(clip.copied, 'Chapter');
      expect(
        tester.widget<EditableText>(find.byType(EditableText).first).controller,
        isNotNull,
      );
      await around.says('menu', 'paste');
      expect(find.text('Chapter'), findsWidgets);
      await closeShell(tester);
    });

    testOn(_mac, 'gives every line a key of its own, as the list has it', (
      tester,
    ) async {
      final around = Around(tester);
      await openShell(tester, file: data('book.pdf'), desktop: around.desktop);
      final keys = <String, String>{};
      for (final MapEntry(key: id, value: line) in around.menu.entries) {
        if (line['key'] case final String key) {
          final all = '${line['held']} $key';
          expect(keys[all], isNull, reason: '$id and ${keys[all]}: $all');
          keys[all] = id;
        }
      }
      expect(keys.length, greaterThan(25));
      expect(linuxKeys, isFalse);
      await closeShell(tester);
    });

    testOn(_linux, 'is not there elsewhere', (tester) async {
      final around = Around(tester);
      await openShell(tester, file: data('book.pdf'), desktop: around.desktop);
      expect(around.times('menus'), 0);
      await closeShell(tester);
    });
  });
}
