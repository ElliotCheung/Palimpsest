// Renders the real app on the files in testdata/ into PNG files, so the
// screens can be checked without a desktop session.
//
//   $env:PALIMPSEST_SCREEN_OUT = '<folder for PNGs>'
//   $env:PALIMPSEST_NATIVE = '<repo>\build\native\Release\palimpsest_native.dll'
//   flutter test test_screens
//
// On Windows it draws with the fonts the app uses there. Elsewhere it takes
// the nearest free ones, so the screens are right in layout and close in
// look.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/shell.dart';
import 'package:palimpsest/ui/theme.dart';
import 'package:path/path.dart' as p;

import '../test/support.dart';

Future<void> _font(String family, List<String> files) async {
  final loader = FontLoader(family);
  var any = false;
  for (final f in files) {
    if (!File(f).existsSync()) continue;
    any = true;
    loader.addFont(
      Future.value(ByteData.sublistView(File(f).readAsBytesSync())),
    );
  }
  if (any) await loader.load();
}

String _pubCache() =>
    Platform.environment['PUB_CACHE'] ??
    (Platform.isWindows
        ? p.join(Platform.environment['LOCALAPPDATA']!, 'Pub', 'Cache')
        : p.join(Platform.environment['HOME']!, '.pub-cache'));

Future<void> loadFonts() async {
  final fluent = p.join(
    _pubCache(),
    'hosted',
    'pub.dev',
    'fluent_ui-4.17.0',
    'fonts',
  );
  await _font('packages/fluent_ui/SegoeIcons', [
    p.join(fluent, 'SegoeIcons.ttf'),
  ]);
  await _font('packages/fluent_ui/FluentIcons', [
    p.join(fluent, 'FluentIcons.ttf'),
  ]);
  // The icon font comes with paper_clay: its folder is in the package list.
  final packages =
      jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
          as Map<String, dynamic>;
  for (final package in (packages['packages'] as List).cast<Map>()) {
    if (package['name'] != 'paper_clay') continue;
    final root = Uri.parse(package['rootUri'] as String);
    final folder = root.isAbsolute
        ? p.fromUri(root)
        : p.normalize(p.join('.dart_tool', p.fromUri(root)));
    await _font('packages/paper_clay/Phosphor', [
      p.join(folder, 'fonts', 'Phosphor.ttf'),
    ]);
  }
  if (Platform.isWindows) {
    const fonts = r'C:\Windows\Fonts';
    await _font('Segoe UI Variable Text', ['$fonts\\SegUIVar.ttf']);
    await _font('Segoe UI Variable Display', ['$fonts\\SegUIVar.ttf']);
    await _font('Segoe UI', ['$fonts\\segoeui.ttf', '$fonts\\seguisb.ttf']);
    await _font('Georgia', ['$fonts\\georgia.ttf']);
    await _font('Microsoft YaHei UI', ['$fonts\\msyh.ttc']);
    await _font('Cascadia Mono', ['$fonts\\consola.ttf']);
    return;
  }
  const liberation = '/usr/share/fonts/truetype/liberation';
  const sans = [
    '$liberation/LiberationSans-Regular.ttf',
    '$liberation/LiberationSans-Bold.ttf',
  ];
  await _font('Segoe UI Variable Text', sans);
  await _font('Segoe UI Variable Display', sans);
  await _font('Segoe UI', sans);
  await _font('Georgia', ['$liberation/LiberationSerif-Regular.ttf']);
  await _font('Microsoft YaHei UI', [
    '/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc',
  ]);
  await _font('Cascadia Mono', ['$liberation/LiberationMono-Regular.ttf']);
}

void main() {
  final out = Platform.environment['PALIMPSEST_SCREEN_OUT'];

  testWidgets('screens', (tester) async {
    if (out == null) {
      markTestSkipped('Set PALIMPSEST_SCREEN_OUT.');
      return;
    }
    await tester.runAsync(loadFonts);
    Directory(out).createSync(recursive: true);
    final tmp = Directory.systemTemp.createTempSync('palimpsest_screens');
    addTearDown(() => tmp.deleteSync(recursive: true));
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final settings = AppSettings.memory();
    final bridge = AgentBridge(
      settings,
      transport: NoPipe.new,
      tick: const Duration(hours: 1),
    )..start();
    final boundary = GlobalKey();
    final latex = copyOf(tmp, 'latex.pdf');
    var next = latex;
    final engine = DirectEngine(null, (_) => [next]);
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: FluentApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          home: AppShell(settings: settings, engine: engine, bridge: bridge),
        ),
      ),
    );

    Future<void> shot(String name) async {
      // Pages are decoded on the real clock: real time passes between
      // frames for the ones the screen asked for.
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 150)),
        );
      }
      await tester.pump();
      await tester.runAsync(() async {
        final render =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await render.toImage();
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File(
          p.join(out, '$name.png'),
        ).writeAsBytesSync(png!.buffer.asUint8List());
      });
    }

    AppShellState shell() => tester.state<AppShellState>(find.byType(AppShell));
    Future<Offset> onPage(int page, double x, double y) async {
      final key = find.byKey(ValueKey('page-$page'));
      final zoom =
          tester.getSize(key).width / shell().session!.info.sizes[page].$1;
      return tester.getTopLeft(key) + Offset(x * zoom, y * zoom);
    }

    await shot('1-start');

    // A LaTeX paper, as it opens.
    await tester.tap(find.byKey(const ValueKey('start-choose')));
    await shot('2-reading');
    final session = shell().session!;

    // Editing: a line picked, its text ready to change.
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    final model = await session.model(0);
    final line = model.lines.firstWhere((l) => l.text.contains('driller'));
    final box = line.quad.bounds;
    await tester.tapAt(
      await onPage(0, (box.left + box.right) / 2, (box.top + box.bottom) / 2),
    );
    await tester.pumpAndSettle();
    final typing = session.typing!;
    final field = find.byKey(const ValueKey('page-typing'));
    await tester.enterText(
      field,
      typing.original.replaceFirst('driller', 'geologist'),
    );
    await tester.pumpAndSettle();
    final typed = tester.widget<EditableText>(field).controller;
    final at = typed.text.indexOf('geologist') + 'geologist'.length;
    typed.selection = TextSelection.collapsed(offset: at);
    await shot('3-typing-on-the-page');
    // More than the line takes: the paragraph sets itself again, and what is
    // under it makes room.
    await tester.enterText(
      field,
      typing.original
          .replaceFirst('driller', 'geologist')
          .replaceFirst(
            'around the borehole',
            'around the borehole, in the reservoir section and above it, '
                'all along the borehole',
          ),
    );
    await tester.pumpAndSettle();
    final grown = typed.text.indexOf('all along the borehole');
    typed.selection = TextSelection(
      baseOffset: grown,
      extentOffset: grown + 'all along the borehole'.length,
    );
    await shot('3b-the-paragraph-grew');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tapAt(
      await onPage(0, (box.left + box.right) / 2, (box.top + box.bottom) / 2),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('page-typing')),
      session.typing!.original.replaceFirst('driller', 'geologist'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('typing-done')));
    await tester.pumpAndSettle();
    await shot('4-changed');

    // Moving: a click picks the paragraph up, whole.
    await tester.tap(find.byKey(const ValueKey('tool-Tool.move')));
    await tester.pumpAndSettle();
    final moving = (await session.model(
      0,
    )).lines.firstWhere((l) => l.text.contains('nearest boundary'));
    await tester.tapAt(
      await onPage(
        0,
        (moving.quad.bounds.left + moving.quad.bounds.right) / 2,
        (moving.quad.bounds.top + moving.quad.bounds.bottom) / 2,
      ),
    );
    await tester.pumpAndSettle();
    await shot('4b-a-paragraph-picked-up');

    // A picture put on the page waits to be dragged and sized.
    session.placing = PlacingPicture(data('blue.png'));
    await tester.pumpAndSettle();
    await shot('4c-a-picture-waits-for-its-place');
    await tester.tapAt(await onPage(0, 400, 180));
    await tester.pumpAndSettle();
    await shot('4d-the-picture-on-the-page');
    // A right click on a picture: its own pixels, saved to a file.
    await tester.tapAt(await onPage(0, 420, 195), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await shot('4d2-the-menu-of-a-picture');
    await tester.tapAt(const Offset(40, 300));
    await tester.pumpAndSettle();

    // New text, typed where the click was, with the font controls under it.
    await tester.tap(find.byKey(const ValueKey('bar-insert')));
    await tester.pumpAndSettle();
    await shot('4e-the-add-menu');
    await tester.tap(find.byKey(const ValueKey('insert-text')));
    await tester.pumpAndSettle();
    await tester.tapAt(await onPage(0, 118, 236));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('page-typing')),
      'Reviewed on 4 May 2026',
    );
    await tester.pumpAndSettle();
    await shot('4f-new-text');
    await tester.tap(find.byKey(const ValueKey('typing-done')));
    await tester.pumpAndSettle();

    // The signature: drawn here, then put on a page like a picture.
    await tester.tap(find.byKey(const ValueKey('bar-insert')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('insert-signature')));
    await tester.pumpAndSettle();
    final pad = tester.getTopLeft(find.byKey(const ValueKey('signature-pad')));
    final pen = await tester.startGesture(
      pad + const Offset(60, 110),
      kind: PointerDeviceKind.mouse,
    );
    for (final by in const [
      Offset(30, -60),
      Offset(20, 70),
      Offset(30, -50),
      Offset(25, 40),
      Offset(40, -30),
      Offset(60, 20),
      Offset(90, -10),
    ]) {
      await pen.moveBy(by);
    }
    await pen.up();
    await tester.pump();
    await shot('4g-signature');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    // The page as it was, for what follows.
    await session.undo();
    await session.undo();
    session.tool = Tool.edit;
    await tester.pumpAndSettle();

    // An assistant asks to connect.
    Future<Map<String, dynamic>> agent(String tool, Map<String, dynamic> a) =>
        bridge.handle(1, jsonEncode({'tool': tool, 'arguments': a}));
    await agent('palimpsest_connect', {'client': 'Claude Code'});
    await shot('5-assistant-asks');

    // Allowed: it reads the page and suggests two corrections.
    bridge.allow();
    await agent('palimpsest_read', {'page': 1});
    await agent('palimpsest_edit', {
      'changes': [
        {
          'op': 'replace',
          'args': {'page': 1, 'find': 'notation', 'replace': 'symbols'},
          'reason': 'The section defines symbols, not a notation.',
        },
        {
          'op': 'replace',
          'args': {'page': 1, 'find': 'Introduction', 'replace': 'Background'},
          'reason': 'Matches the heading used in the outline.',
        },
      ],
    });
    await tester.tap(find.byKey(const ValueKey('side-view-SideView.changes')));
    await shot('6-suggestions');

    // A book: a paragraph that goes on on the next page is typed in, and
    // its block has handles.
    session.pick(null);
    await session.save();
    next = copyOf(tmp, 'pages.pdf');
    await tester.tap(find.byKey(const ValueKey('side-open')));
    await tester.pumpAndSettle();
    final book = shell().session!;
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Smaller (Ctrl −)'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byKey(const ValueKey('tool-Tool.edit')));
    await tester.pumpAndSettle();
    book.goTo(0, y: 200);
    await tester.pumpAndSettle();
    Future<Offset> middleOf(int page, String words) async {
      final b = (await book.model(
        page,
      )).lines.firstWhere((l) => l.text.startsWith(words)).quad.bounds;
      return onPage(page, (b.left + b.right) / 2, (b.top + b.bottom) / 2);
    }

    await tester.tapAt(
      await middleOf(0, 'Most of what follows'),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await shot('7-a-paragraph-over-two-pages');
    final across = book.typing!;
    book.moveCaret(across.para.at[1] + 12, across.para.at[2] + 30);
    await shot('7b-selected-over-two-pages');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // Its block is sized: the text follows the hand.
    await tester.tap(find.byKey(const ValueKey('tool-Tool.move')));
    await tester.pumpAndSettle();
    book.goTo(1);
    await tester.pumpAndSettle();
    await tester.tapAt(
      await middleOf(1, 'The boats had names'),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await shot('7c-a-block-with-its-handles');
    final block = (book.picked! as PickedBlock).para!.parts.single.box;
    final hand = await tester.startGesture(
      await onPage(1, block.right, (block.top + block.bottom) / 2) +
          const Offset(6, 0),
      kind: PointerDeviceKind.mouse,
    );
    await hand.moveBy(const Offset(-40, 0));
    await hand.moveBy(const Offset(-60, 0));
    await tester.pumpAndSettle();
    await shot('7d-the-block-made-narrower');
    await hand.up();
    await tester.pumpAndSettle();
    // One line of it, to start a paragraph with.
    final one = (book.picked! as PickedBlock).lines[4].quad.bounds;
    await tester.tapAt(
      await onPage(1, (one.left + one.right) / 2, (one.top + one.bottom) / 2),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await shot('7e-a-line-to-start-a-paragraph-with');

    // A locked file.
    book.pick(null);
    await book.save();
    next = data('enc-user.pdf');
    await tester.tap(find.byKey(const ValueKey('side-open')));
    await shot('8-locked');
    await closeShell(tester);
    bridge.dispose();
  });
}
