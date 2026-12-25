import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:paper_clay/glass.dart';

import 'agent/bridge.dart';
import 'agent/stdio.dart';
import 'app.dart';
import 'app_settings.dart';

Future<void> main(List<String> arguments) async {
  // `palimpsest.exe --mcp`: an assistant host's connection to the open window
  // (Windows; on Linux and macOS that is bin/palimpsest_mcp.dart).
  if (arguments.isNotEmpty && arguments.first == '--mcp') {
    exit(await runAgentStdio(arguments));
  }
  WidgetsFlutterBinding.ensureInitialized();
  await Glass.prepare();
  final settings = AppSettings.load();
  final bridge = AgentBridge(settings)..start();
  runApp(
    PalimpsestApp(
      initialFile: launchFile(arguments),
      settings: settings,
      bridge: bridge,
    ),
  );
}

/// `palimpsest <file.pdf>` or `palimpsest --open <file.pdf>`.
String? launchFile(List<String> arguments) {
  final i = arguments.indexOf('--open');
  if (i >= 0 && i + 1 < arguments.length) return arguments[i + 1];
  final bare = arguments.where((a) => !a.startsWith('--')).toList();
  return bare.length == 1 ? bare.single : null;
}
