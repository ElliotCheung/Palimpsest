// The window as it is on a Mac: the pages fill it, and the sidebar, the bar
// and the panel at the foot float over them. Apple's glass itself can only be
// seen there (tool/mac_pictures.sh); the layout is the same here.
//
// PALIMPSEST_TEST_GLASS=1 flutter test runs every other test of the window in
// this layout too.
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/keys.dart';
import 'package:palimpsest/ui/viewer.dart';
import 'package:paper_clay/window.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  setUpAll(
    () => tmp = Directory.systemTemp.createTempSync('palimpsest_glass_test'),
  );
  tearDownAll(() => tmp.deleteSync(recursive: true));

  Finder page(int i) => find.byKey(ValueKey('page-$i'));

  testWidgets('elsewhere nothing floats', (tester) async {
    await openShell(tester, file: data('book.pdf'), look: GlassLook.none);
    expect(find.byType(GlassPane), findsNothing);
    final pages = tester.getRect(find.byType(DocViewer));
    expect(pages.left, sidebarWidth);
    expect(
      pages.top,
      greaterThan(
        tester.getRect(find.byKey(const ValueKey('bar-file'))).bottom,
      ),
    );
    await closeShell(tester);
  });

  testWidgets('the pages fill the window and start clear of the glass', (
    tester,
  ) async {
    final shell = await openShell(
      tester,
      file: data('book.pdf'),
      look: macLook,
    );
    final window = Offset.zero & const Size(1600, 1000);
    expect(tester.getRect(find.byType(DocViewer)), window);
    final first = tester.getRect(page(0));
    expect(first.top, PaperFrame.head + DocViewer.margin);
    // In the middle of what the sidebar leaves.
    expect(first.center.dx, moreOrLessEquals((sidebarWidth + 1600) / 2));
    // The bar is beside the sidebar, and beside the window's three buttons
    // once the sidebar is hidden.
    expect(tester.getRect(find.byType(PaperBar)).left, sidebarWidth + 8);
    await tester.tap(find.byTooltip(AppKeys.name('Hide the sidebar (Ctrl+B)')));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(PaperBar)).left, 76 + 8);
    expect(tester.getRect(page(0)).center.dx, moreOrLessEquals(800));
    // Scrolled, they go by under the bar.
    shell.session!.goTo(1);
    await tester.pumpAndSettle();
    expect(tester.getRect(page(1)).top, PaperFrame.head + 8);
    expect(tester.getRect(page(0)).bottom, lessThan(PaperFrame.head));
    expect(sessionOf(shell).page, 1);
    await closeShell(tester);
  });

  testWidgets('larger and smaller keep the middle of what is seen', (
    tester,
  ) async {
    final shell = await openShell(
      tester,
      file: data('pages.pdf'),
      look: macLook,
    );
    shell.session!.goTo(2, y: 300);
    await tester.pumpAndSettle();
    // Which point of the page is in the middle of the room under the bar.
    double middle() {
      final box = tester.getRect(page(2));
      return ((PaperFrame.head + 1000) / 2 - box.top) / box.height;
    }

    final before = middle();
    await tester.tap(find.byTooltip('Larger (${keyName('Ctrl +')})'));
    await tester.pumpAndSettle();
    expect(middle(), moreOrLessEquals(before, epsilon: .01));
    await closeShell(tester);
  });

  testWidgets('what is typed in stays clear of the panel at the foot', (
    tester,
  ) async {
    final shell = await openShell(
      tester,
      file: copyOf(tmp, 'pages.pdf'),
      look: macLook,
    );
    final desk = Desk(tester, shell), session = shell.session!;
    await desk.use(Tool.edit);
    session.goTo(0, y: 250);
    await desk.settle();
    await desk.clickLine(0, 'Most of what follows');
    final panel = tester.getRect(find.byType(PaperFoot));
    expect(panel.bottom, 1000 - PaperBar.gap);
    expect(panel.left, greaterThan(sidebarWidth));
    // Line by line to the end of it, and back: the pages move before the
    // caret is under the panel, or under the bar.
    for (final key in [
      for (var i = 0; i < 6; i++) LogicalKeyboardKey.arrowDown,
      for (var i = 0; i < 6; i++) LogicalKeyboardKey.arrowUp,
    ]) {
      await desk.press(key);
      final (page, (x0, y0, x1, y1)) = session.caret!;
      final caret = Rect.fromPoints(
        desk.at(page, x0, y0),
        desk.at(page, x1, y1),
      );
      expect(caret.top, greaterThan(PaperFrame.head));
      expect(caret.bottom, lessThan(panel.top));
    }
    await closeShell(tester);
  });

  testWidgets('a Mac\'s buttons name the keys of a Mac', (tester) async {
    await openShell(tester, file: data('book.pdf'), look: macLook);
    final here = AppKeys.mac;
    addTearDown(() => AppKeys.mac = here);
    await tester.tap(find.byTooltip('Larger (${keyName('Ctrl +')})'));
    AppKeys.mac = true;
    await tester.pumpAndSettle();
    expect(find.byTooltip('Larger (⌘+)'), findsOneWidget);
    expect(find.byTooltip('Find words in the file (⌘F)'), findsOneWidget);
    await closeShell(tester);
  });

  testWidgets('a menu and the search stand on glass', (tester) async {
    await openShell(tester, file: data('book.pdf'), look: macLook);
    await tester.tap(find.byKey(const ValueKey('bar-file')));
    await tester.pumpAndSettle();
    expect(
      find.ancestor(
        of: find.text('Close this file'),
        matching: find.byType(GlassPane),
      ),
      findsOneWidget,
    );
    await closeShell(tester);
  });
}
