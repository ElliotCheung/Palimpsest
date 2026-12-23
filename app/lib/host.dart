/// What differs between Windows, Linux and macOS, in one place: which key
/// goes with a letter for a command, where settings live, what an assistant
/// host starts, and how a link is handed to the system.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

/// A command key with a letter: Control, or Command on a Mac.
SingleActivator command(LogicalKeyboardKey key, {bool shift = false}) =>
    SingleActivator(
      key,
      control: !Platform.isMacOS,
      meta: Platform.isMacOS,
      shift: shift,
    );

/// Whether that key is down now (for the wheel).
bool get commandPressed => Platform.isMacOS
    ? HardwareKeyboard.instance.isMetaPressed
    : HardwareKeyboard.instance.isControlPressed;

/// 'Ctrl S' as this system writes it: '⌘ S' on a Mac.
String shortcut(String keys) =>
    Platform.isMacOS ? keys.replaceAll('Ctrl', '⌘') : keys;

/// Where settings are kept when nothing names another file:
/// `%LOCALAPPDATA%\Palimpsest` on Windows, `~/Library/Application
/// Support/Palimpsest` on macOS, `$XDG_CONFIG_HOME/palimpsest` (usually
/// `~/.config/palimpsest`) on Linux. Null when the system names no such
/// place, and under `flutter test`, which must not touch a person's own.
String? settingsFolder([Map<String, String>? environment, String? system]) {
  final env = environment ?? Platform.environment;
  final os = system ?? Platform.operatingSystem;
  if (environment == null && env.containsKey('FLUTTER_TEST')) return null;
  String? set(String name) {
    final value = env[name];
    return value == null || value.isEmpty ? null : value;
  }

  switch (os) {
    case 'windows':
      final base = set('LOCALAPPDATA');
      return base == null ? null : p.windows.join(base, 'Palimpsest');
    case 'macos':
      final home = set('HOME');
      return home == null
          ? null
          : p.posix.join(home, 'Library', 'Application Support', 'Palimpsest');
    default:
      final config = set('XDG_CONFIG_HOME');
      final home = set('HOME');
      if (config != null && p.posix.isAbsolute(config)) {
        return p.posix.join(config, 'palimpsest');
      }
      return home == null ? null : p.posix.join(home, '.config', 'palimpsest');
  }
}

/// The program an assistant host starts to reach this Palimpsest. On
/// Windows it is this program itself, started with `--mcp`; elsewhere it is
/// the small helper beside it, `<program>-mcp`, because there a program
/// with a window cannot also run without one.
String assistantProgram([String? program, String? system]) {
  final exe = program ?? Platform.resolvedExecutable;
  return (system ?? Platform.operatingSystem) == 'windows' ? exe : '$exe-mcp';
}

/// Hands a web or mail address to the system, which opens it in the
/// person's own browser or mail program. Errors are swallowed: the address
/// is on screen either way.
Future<void> openAddress(String address) async {
  final (program, arguments) = switch (Platform.operatingSystem) {
    'windows' => ('rundll32', ['url.dll,FileProtocolHandler', address]),
    'macos' => ('open', [address]),
    _ => ('xdg-open', [address]),
  };
  try {
    await Process.start(program, arguments, mode: ProcessStartMode.detached);
  } on Object {
    // Nothing to do: the bar still shows the address.
  }
}
