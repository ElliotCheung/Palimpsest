import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/desktop.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/keys.dart';
import 'package:palimpsest/ui/shell.dart';
import 'package:palimpsest/ui/theme.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

/// A file of testdata/, at the top of the repository.
String data(String name) {
  var dir = Directory.current.path;
  for (var i = 0; i < 4; i++) {
    final file = p.join(dir, 'testdata', name);
    if (File(file).existsSync()) return file;
    dir = p.dirname(dir);
  }
  throw StateError('testdata/$name not found');
}

/// A copy of a testdata file that a test may write over.
String copyOf(Directory tmp, String name) {
  final to = p.join(tmp.path, '${DateTime.now().microsecondsSinceEpoch}-$name');
  File(data(name)).copySync(to);
  return to;
}

/// Writes a PDF of [objects] at [path], numbered from 1; the first is the
/// catalog.
void writeObjects(String path, List<String> objects) {
  final out = StringBuffer('%PDF-1.4\n');
  final at = <int>[];
  for (final (i, object) in objects.indexed) {
    at.add(out.length);
    out.write('${i + 1} 0 obj\n$object\nendobj\n');
  }
  final table = out.length;
  out.write('xref\n0 ${at.length + 1}\n0000000000 65535 f \n');
  for (final place in at) {
    out.write('${'$place'.padLeft(10, '0')} 00000 n \n');
  }
  out.write(
    'trailer\n<< /Size ${at.length + 1} /Root 1 0 R >>\n'
    'startxref\n$table\n%%EOF\n',
  );
  File(path).writeAsStringSync('$out');
}

/// What the window floats its controls on: nothing, as on Windows and Linux.
/// With PALIMPSEST_TEST_GLASS set, every test of the window runs in the Mac's
/// layout (drawn by Flutter, so on any computer).
final GlassLook testLook = Platform.environment['PALIMPSEST_TEST_GLASS'] == null
    ? GlassLook.none
    : macLook;

/// The layout on a Mac, with its three buttons in the head of the window.
const macLook = GlassLook(GlassMaterial.frosted, bar: 52, lights: 76);

Widget host(Widget child, {bool dark = false, GlassLook? look}) {
  // A test is set to another platform than the computer it runs on.
  AppKeys.mac = asMac ?? Platform.isMacOS;
  return PaperApp(
    title: 'Palimpsest',
    look: look ?? testLook,
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    home: child,
  );
}

/// Whether the window has a Mac's keys and pointers; null for those of the
/// computer the test runs on.
bool? asMac;

/// For a test that presses Home and End to go along a line, which a Mac's do
/// not: the keys are those of Windows, on a Mac too.
void pcKeys() {
  asMac = false;
  addTearDown(() => asMac = null);
}

/// The key that goes with a letter for a command: Control, or a Mac's Command.
LogicalKeyboardKey get commandKey =>
    AppKeys.mac ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;

/// A transport nothing arrives on, for a bridge that is driven by
/// [AgentBridge.handle].
class NoPipe implements AgentTransport {
  Map<String, dynamic>? described;
  @override
  void start() {}
  @override
  List<Map<String, dynamic>> poll() => const [];
  @override
  void reply(int id, Map<String, dynamic> response) {}
  @override
  void stop() {}
  @override
  void describe(Map<String, dynamic> window) => described = window;
}

/// The window on [file] (or on the start page), with the engine answering
/// at once.
Future<AppShellState> openShell(
  WidgetTester tester, {
  String? file,
  DirectEngine? engine,
  AppSettings? settings,
  AgentBridge? bridge,
  bool dark = false,
  GlassLook? look,
  Desktop? desktop,
}) async {
  final kept = settings ?? AppSettings.memory();
  final direct = engine ?? DirectEngine();
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    host(
      ListenableBuilder(
        listenable: kept,
        builder: (context, _) => AppShell(
          initialFile: file,
          settings: kept,
          engine: direct,
          bridge: bridge,
          desktop: desktop,
        ),
      ),
      dark: dark,
      look: look,
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<AppShellState>(find.byType(AppShell));
}

/// Closes the window, so nothing of it is left for the next test.
Future<void> closeShell(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 300));
}

DocSession sessionOf(AppShellState shell) => shell.session!;

/// A file open in the window, and what the hands do there.
class Desk {
  final WidgetTester tester;
  final AppShellState shell;
  Desk(this.tester, this.shell);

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

  /// A click on the edge of the block that line [l] of [page] stands in: on
  /// its left, level with the line.
  Future<void> pick(int page, PageLine l) async {
    final box = PickedBlock.of(await session.model(page), l).box;
    final b = l.quad.bounds;
    await click(page, box.left - 6 / zoom, (b.top + b.bottom) / 2);
  }

  Future<void> pickLine(int page, String words) async =>
      pick(page, await line(page, words));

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
  /// letter on the computer the test runs on, Control or a Mac's Command.
  Future<void> press(
    LogicalKeyboardKey key, {
    bool control = false,
    bool command = false,
  }) async {
    final held = command
        ? commandKey
        : control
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

/// The file at [path] in the window at [page], small enough for two pages to
/// be in view, with [tool] in hand.
Future<Desk> openDesk(
  WidgetTester tester,
  String path,
  Tool tool, {
  int page = 0,
  DirectEngine? engine,
}) async {
  final shell = await openShell(tester, file: path, engine: engine);
  final desk = Desk(tester, shell);
  for (var i = 0; i < 4; i++) {
    await tester.tap(find.byTooltip('Smaller (${keyName('Ctrl −')})'));
    await tester.pumpAndSettle();
  }
  await desk.use(tool);
  if (page > 0) {
    desk.session.goTo(page);
    await tester.pumpAndSettle();
  }
  return desk;
}

/// A test of the window with the keys and the pointers of [system], on
/// whichever computer it runs.
void testOn(
  TargetPlatform system,
  String what,
  Future<void> Function(WidgetTester tester) test,
) => testWidgets('$what, on ${system.name}', (tester) async {
  asMac = system == TargetPlatform.macOS;
  addTearDown(() => asMac = null);
  await test(tester);
}, variant: TargetPlatformVariant.only(system));

/// Each system Palimpsest runs on.
const systems = [
  TargetPlatform.windows,
  TargetPlatform.linux,
  TargetPlatform.macOS,
];

/// The system's clipboard while a test runs.
class Clip {
  String? copied;

  Clip(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          copied = (call.arguments as Map)['text'] as String?;
        case 'Clipboard.getData':
          return copied == null ? null : {'text': copied};
        case 'Clipboard.hasStrings':
          return {'value': copied != null};
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
  }
}

/// The system the window stands in, as far as the app sees it: what it is told,
/// and what it says itself.
class Around {
  final WidgetTester tester;
  final Desktop desktop;

  /// The calls the app made, newest last.
  final told = <(String, Object?)>[];

  /// What it answers to a call of that name.
  final answers = <String, Object?>{};

  Around(this.tester, {String? places})
    : desktop = Desktop(places: WindowPlaces(places)) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(Desktop.channel, (call) async {
      told.add((call.method, call.arguments));
      return answers[call.method];
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(Desktop.channel, null);
      desktop.dispose();
    });
  }

  Object? last(String method) =>
      told.where((t) => t.$1 == method).lastOrNull?.$2;

  int times(String method) => told.where((t) => t.$1 == method).length;

  /// The runner says something.
  Future<void> says(String method, [Object? arguments]) async {
    const codec = StandardMethodCodec();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      Desktop.channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  /// The lines of the Mac's menu bar that have a name, by that name.
  Map<String, Map<Object?, Object?>> get menu {
    final lines = <String, Map<Object?, Object?>>{};
    void gather(Object? entries) {
      for (final e in (entries as List? ?? const []).cast<Map>()) {
        if (e['id'] case final String id) lines[id] = e;
        gather(e['items']);
      }
    }

    gather(last('menus'));
    return lines;
  }

  bool offers(String id) => menu[id]!['off'] != true;
}

/// Presses [key] with what is held beside it. [command] is Ctrl, or a Mac's
/// Command.
Future<void> pressKey(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool command = false,
  bool control = false,
  bool shift = false,
  bool alt = false,
}) async {
  final held = [
    if (command) commandKey,
    if (control) LogicalKeyboardKey.controlLeft,
    if (alt) LogicalKeyboardKey.altLeft,
    if (shift) LogicalKeyboardKey.shiftLeft,
  ];
  for (final one in held) {
    await tester.sendKeyDownEvent(one);
  }
  await tester.sendKeyEvent(key);
  for (final one in held.reversed) {
    await tester.sendKeyUpEvent(one);
  }
  await tester.pumpAndSettle();
}
