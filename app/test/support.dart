import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';
import 'package:palimpsest/ui/shell.dart';
import 'package:palimpsest/ui/theme.dart';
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

Widget host(Widget child) =>
    FluentApp(theme: buildTheme(Brightness.light), home: child);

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
}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    host(
      AppShell(
        initialFile: file,
        settings: settings ?? AppSettings.memory(),
        engine: engine ?? DirectEngine(),
        bridge: bridge,
      ),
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
