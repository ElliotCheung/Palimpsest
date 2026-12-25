import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/glass.dart';

import 'agent/bridge.dart';
import 'app_settings.dart';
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

  const PalimpsestApp({
    super.key,
    this.initialFile,
    this.settings,
    this.engine = const IsolateEngine(),
    this.bridge,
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
      return GlassScope(
        child: FluentApp(
          title: 'Palimpsest',
          debugShowCheckedModeBanner: false,
          themeMode: switch (_settings.theme) {
            ThemeChoice.system => ThemeMode.system,
            ThemeChoice.light => ThemeMode.light,
            ThemeChoice.dark => ThemeMode.dark,
          },
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          builder: (context, child) => WindowFrameTheme(
            channel: windowChannel,
            child: child ?? const SizedBox.shrink(),
          ),
          home: AppShell(
            initialFile: widget.initialFile,
            settings: _settings,
            engine: widget.engine,
            bridge: widget.bridge,
          ),
        ),
      );
    },
  );
}
