/// What differs between Windows, Linux and macOS, in one place: whether
/// the command key is down, where settings live, what an assistant
/// host starts, and how a link is handed to the system.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:paper_clay/look.dart' show AppKeys;
import 'package:path/path.dart' as p;

/// Whether the command key is down now (for the wheel): Control, or Command
/// on a Mac.
bool get commandPressed => AppKeys.mac
    ? HardwareKeyboard.instance.isMetaPressed
    : HardwareKeyboard.instance.isControlPressed;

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

/// What the button is called that shows a file where it lies.
String get showInFolderWords => switch (defaultTargetPlatform) {
  TargetPlatform.macOS => 'Show in Finder',
  TargetPlatform.windows => 'Show in File Explorer',
  _ => 'Show in its folder',
};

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
