/// The window as the system has it: what it is called there, where it stands,
/// what is dropped on it, and on a Mac the menu bar.
///
/// Flutter draws what is inside the window. What is round it belongs to the
/// system, and each runner does its part of it over one channel:
/// `windows/runner/desktop.cpp`, `linux/runner/window.cc` and
/// `macos/Runner/Desktop.swift`. A runner leaves out what its system has not,
/// or has in another way, and nothing here depends on an answer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'ui/theme.dart' show AppKeys;

/// Where a window stands, in the runner's own units. Linux gives no place: the
/// desktop puts its windows where it likes.
@immutable
class WindowPlace {
  final int? left, top;
  final int width, height;

  /// It fills the screen; the rest is where it goes back to.
  final bool maximized;
  const WindowPlace({
    this.left,
    this.top,
    required this.width,
    required this.height,
    this.maximized = false,
  });

  Map<String, Object> toJson() => {
    'left': ?left,
    'top': ?top,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  /// Null for anything that is no place a window could have.
  static WindowPlace? from(Object? said) {
    if (said is! Map) return null;
    int? number(String key) => (said[key] as num?)?.round();
    final width = number('width'), height = number('height');
    if (width == null || height == null || width < 200 || height < 200) {
      return null;
    }
    return WindowPlace(
      left: number('left'),
      top: number('top'),
      width: width,
      height: height,
      maximized: said['maximized'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WindowPlace && mapEquals(other.toJson(), toJson());

  @override
  int get hashCode => Object.hash(left, top, width, height, maximized);
}

/// Keeps the place of the window from one start to the next, in `window.json`
/// beside the settings. A file of its own: it is written whenever the window
/// is moved, and two windows must not take each other's settings back.
class WindowPlaces {
  final String? path;
  const WindowPlaces(this.path);

  /// Beside the settings at [settings]; nowhere when there are none.
  WindowPlaces.beside(String? settings)
    : path = settings == null
          ? null
          : p.join(p.dirname(settings), 'window.json');

  WindowPlace? read() {
    final file = path;
    if (file == null) return null;
    try {
      return WindowPlace.from(jsonDecode(File(file).readAsStringSync()));
    } catch (_) {
      return null;
    }
  }

  void write(WindowPlace place) {
    final file = path;
    if (file == null) return;
    try {
      Directory(p.dirname(file)).createSync(recursive: true);
      File('$file.tmp')
        ..writeAsStringSync(jsonEncode(place.toJson()))
        ..renameSync(file);
    } catch (_) {
      // It opens where it did before, then.
    }
  }
}

/// The open file, as the title of the window tells it.
@immutable
class WindowTitle {
  /// The path of the file; null when none is open.
  final String? path;
  final bool changed;
  const WindowTitle(this.path, {this.changed = false});

  /// The file alone, with a mark while it holds changes that are not saved.
  String? get name =>
      path == null ? null : '${changed ? '*' : ''}${p.basename(path!)}';

  /// What the window is called where the system shows it: on the title bar and
  /// the taskbar, and among the open windows. Each system has a form of its
  /// own. A Mac names the file alone, and marks a changed one on the button
  /// that closes the window.
  String on(TargetPlatform system) {
    final file = path;
    if (file == null) return 'Palimpsest';
    return switch (system) {
      TargetPlatform.macOS => p.basename(file),
      TargetPlatform.windows => '$name - Palimpsest',
      _ => '$name — Palimpsest',
    };
  }

  /// The folder, for a head bar that has a second line (GNOME).
  String folder([Map<String, String>? environment]) {
    final file = path;
    if (file == null) return '';
    final folder = p.dirname(file);
    final home = (environment ?? Platform.environment)['HOME'];
    if (home == null || home.isEmpty) return folder;
    if (p.equals(folder, home)) return '~';
    return p.isWithin(home, folder)
        ? p.join('~', p.relative(folder, from: home))
        : folder;
  }

  @override
  bool operator ==(Object other) =>
      other is WindowTitle && other.path == path && other.changed == changed;

  @override
  int get hashCode => Object.hash(path, changed);
}

/// One line of a Mac's menu bar, or one of its menus.
@immutable
class MenuEntry {
  final String title;

  /// Names it to the runner and in tests. A menu needs none.
  final String? id;

  /// Its key as Windows has it, like everywhere in the app (`Ctrl Shift S`).
  final String? keys;
  final bool enabled, checked;
  final VoidCallback? onRun;

  /// What the menu holds.
  final List<MenuEntry>? items;

  /// A line that is the system's own (the services, the full screen), or a
  /// menu it looks after (`window`, `help`).
  final String? system;

  const MenuEntry(
    this.id,
    this.title, {
    this.keys,
    this.enabled = true,
    this.checked = false,
    required this.onRun,
  }) : items = null,
       system = null;

  const MenuEntry.menu(this.title, this.items, {this.system})
    : id = null,
      keys = null,
      enabled = true,
      checked = false,
      onRun = null;

  const MenuEntry.system(String this.system, [this.title = ''])
    : id = null,
      keys = null,
      enabled = true,
      checked = false,
      onRun = null,
      items = null;

  /// The line between two groups.
  static const line = MenuEntry.system('line');

  Map<String, Object> toJson() {
    final key = keys == null ? null : macKey(keys!);
    return {
      if (title.isNotEmpty) 'title': title,
      'id': ?id,
      'system': ?system,
      if (key != null) ...{'key': key.key, 'held': key.held},
      if (!enabled) 'off': true,
      if (checked) 'checked': true,
      if (items case final items?) 'items': [for (final i in items) i.toJson()],
    };
  }
}

/// [keys] as a Mac's menu takes them: the character, and what is held with it.
({String key, List<String> held}) macKey(String keys) {
  const held = {
    'Ctrl': 'command',
    'Control': 'control',
    'Alt': 'option',
    'Shift': 'shift',
  };
  // The characters AppKit has for keys that write none.
  const named = {
    'Up': '\u{F700}',
    'Down': '\u{F701}',
    'Left': '\u{F702}',
    'Right': '\u{F703}',
    'F1': '\u{F704}',
    'F2': '\u{F705}',
    'Backspace': '\u{8}',
    '−': '-',
  };
  final parts = keys.split(' ');
  return (
    key: named[parts.last] ?? parts.last.toLowerCase(),
    held: [for (final part in parts) ?held[part]],
  );
}

/// This window's side of the channel to the runner.
class Desktop {
  final WindowPlaces places;

  /// Each runner listens on it. PaperApp says there whether the look is dark.
  static const channel = MethodChannel('palimpsest/window');

  Desktop({this.places = const WindowPlaces(null)}) {
    channel.setMethodCallHandler(_heard);
  }

  /// Files the system hands to the app: from Finder, or let go on the Dock.
  ValueChanged<List<String>>? onOpen;

  /// Files that were let go over the window, and where.
  void Function(List<String> files, Offset at)? onDrop;

  /// Whether files are held over the window now.
  final dropping = ValueNotifier(false);

  /// Whether the window fills the screen, without its title. On a Mac the
  /// system looks after that by itself.
  final fullScreen = ValueNotifier(false);

  final _actions = <String, VoidCallback>{};

  Future<Object?> _heard(MethodCall call) async {
    List<String> files(Object? said) => [
      for (final f in said as List? ?? const [])
        if (f is String) f,
    ];
    switch (call.method) {
      case 'open':
        onOpen?.call(files(call.arguments));
      case 'dropping':
        dropping.value = call.arguments == true;
      case 'drop':
        dropping.value = false;
        final said = call.arguments as Map;
        onDrop?.call(
          files(said['files']),
          Offset((said['x'] as num).toDouble(), (said['y'] as num).toDouble()),
        );
      case 'fullScreen':
        fullScreen.value = call.arguments == true;
      case 'placed':
        if (WindowPlace.from(call.arguments) case final place?) {
          places.write(place);
        }
      case 'menu':
        _actions[call.arguments]?.call();
    }
    return null;
  }

  Future<T?> _ask<T>(String method, [Object? arguments]) async {
    try {
      return await channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      // This system has no such thing, or there is no runner (tests).
    } on PlatformException {
      // Nothing the window needs to go on.
    }
    return null;
  }

  /// Puts the window where it was, before it is first seen.
  Future<void> restore() async {
    if (places.read() case final place?) await _ask('place', place.toJson());
  }

  /// Tells the runner that files can be opened now; the ones that came before
  /// come back through [onOpen].
  Future<void> ready() async {
    final waiting = await _ask<List<Object?>>('ready') ?? const [];
    if (waiting.isNotEmpty) onOpen?.call([...waiting.whereType<String>()]);
  }

  WindowTitle? _title;

  void title(WindowTitle title) {
    if (title == _title) return;
    _title = title;
    unawaited(
      _ask('title', {
        'title': title.on(defaultTargetPlatform),
        'name': ?title.name,
        'folder': title.folder(),
        'path': ?title.path,
        'changed': title.changed,
      }),
    );
  }

  void toggleFullScreen() => unawaited(_ask('fullScreen', !fullScreen.value));

  List<String>? _recent;

  /// The files that were open last, newest first, for the lists the system
  /// keeps of them: the taskbar's, the Dock's, a Linux desktop's.
  void recent(List<String> files) {
    final was = _recent;
    if (was != null && listEquals(was, files)) return;
    _recent = files;
    unawaited(
      _ask('recent', {
        'files': files,
        if (was != null && files.isNotEmpty && files.first != was.firstOrNull)
          'opened': files.first,
        if (was != null)
          'gone': [
            for (final f in was)
              if (!files.contains(f) && files.length < was.length) f,
          ],
      }),
    );
  }

  /// Opens [file] in a window of its own. A Mac's system hands every file to
  /// the program that runs, where Windows and Linux start another.
  void openBeside(String file) => unawaited(_ask('openBeside', file));

  /// Shows [file] where it lies, in the system's own file manager.
  void reveal(String file) => unawaited(_ask('reveal', file));

  /// The desktop's own file dialog, where the runner shows it (Linux); null
  /// where the engine does.
  Future<List<String>?> pick(Map<String, Object?> request) async {
    final files = await _ask<List<Object?>>('pick', request);
    return files == null ? null : [...files.whereType<String>()];
  }

  String? _menus;

  /// Sets the menu bar, which only a Mac has.
  void menus(List<MenuEntry> menus) {
    if (!AppKeys.mac) return;
    _actions.clear();
    void gather(List<MenuEntry> entries) {
      for (final e in entries) {
        if (e.id case final id?) _actions[id] = e.onRun ?? () {};
        if (e.items case final items?) gather(items);
      }
    }

    gather(menus);
    final said = [for (final m in menus) m.toJson()];
    final now = jsonEncode(said);
    if (now == _menus) return;
    _menus = now;
    unawaited(_ask('menus', said));
  }

  void dispose() {
    channel.setMethodCallHandler(null);
    dropping.dispose();
    fullScreen.dispose();
  }
}
