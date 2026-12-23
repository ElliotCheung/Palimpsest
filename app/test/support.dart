import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:galley/agent/bridge.dart';
import 'package:galley/app_settings.dart';
import 'package:galley/engine.dart';
import 'package:galley/session.dart';
import 'package:galley/ui/shell.dart';
import 'package:galley/ui/theme.dart';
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
