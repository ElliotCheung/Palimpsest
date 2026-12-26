import 'package:fluent_ui/fluent_ui.dart';

import 'agent/bridge.dart';
import 'app_settings.dart';
import 'desktop.dart';
import 'engine.dart';
import 'ui/shell.dart';
import 'ui/theme.dart';

class PalimpsestApp extends StatefulWidget {
  /// A file named on the command line.
  final String? initialFile;
  final AppSettings? settings;

  /// The PDF engine; on isolates of its own unless a test says otherwise.
  final Engine engine;

  /// The assistant connection (none in tests).
  final AgentBridge? bridge;

  /// The window as the system has it (none in tests).
  final Desktop? desktop;

  const PalimpsestApp({
    super.key,
    this.initialFile,
    this.settings,
    this.engine = const IsolateEngine(),
    this.bridge,
    this.desktop,
  });

  @override
  State<PalimpsestApp> createState() => _PalimpsestAppState();
}

class _PalimpsestAppState extends State<PalimpsestApp> {
  late final AppSettings _settings = widget.settings ?? AppSettings.load();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _settings,
    builder: (context, _) {
      return PaperApp(
        title: 'Palimpsest',
        channel: Desktop.channel.name,
        themeMode: switch (_settings.theme) {
          ThemeChoice.system => ThemeMode.system,
          ThemeChoice.light => ThemeMode.light,
          ThemeChoice.dark => ThemeMode.dark,
        },
        home: AppShell(
          initialFile: widget.initialFile,
          settings: _settings,
          engine: widget.engine,
          bridge: widget.bridge,
          desktop: widget.desktop,
        ),
      );
    },
  );
}
