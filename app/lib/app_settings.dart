import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'bookmarks.dart';
import 'host.dart';

enum ThemeChoice { system, light, dark }

/// An assistant host the person set up: it attaches without asking. Only a
/// hash of its pairing key is kept. Pairing keys tell hosts apart; they are
/// not a defence against other programs of the same Windows user.
typedef AssistantHost = ({String name, String keyHash});

String pairingKeyHash(String key) =>
    sha256.convert(utf8.encode(key)).toString();

String newPairingKey() {
  final random = Random.secure();
  return base64Url
      .encode([for (var i = 0; i < 24; i++) random.nextInt(256)])
      .replaceAll('=', '');
}

/// User preferences: theme, recent files and assistants. Stored only when
/// changed, as `settings.json` in this system's place for them (see
/// [settingsFolder]; on Windows `%LOCALAPPDATA%\Palimpsest`), or the file
/// PALIMPSEST_SETTINGS names; never inside a PDF or beside one.
class AppSettings extends ChangeNotifier {
  final String? path;
  ThemeChoice _theme;
  List<String> _recent;
  late bool _assistants, _sharePages, _darkPages;
  late List<AssistantHost> _hosts;
  late String _author;

  /// The places the person bookmarked, in a file of their own beside this one.
  late final bookmarks = BookmarkStore(
    path == null ? null : p.join(p.dirname(path!), 'bookmarks.json'),
  );

  AppSettings._(
    this.path,
    this._theme,
    this._recent, {
    bool assistants = true,
    bool sharePages = true,
    List<AssistantHost> hosts = const [],
    String author = '',
    bool darkPages = true,
  }) {
    _assistants = assistants;
    _sharePages = sharePages;
    _hosts = hosts;
    _author = author;
    _darkPages = darkPages;
  }

  /// In memory only (tests).
  AppSettings.memory({
    ThemeChoice theme = ThemeChoice.system,
    bool assistants = true,
  }) : this._(null, theme, [], assistants: assistants);

  static String? defaultPath() {
    final override = Platform.environment['PALIMPSEST_SETTINGS'];
    if (override != null && override.isNotEmpty) return override;
    final folder = settingsFolder();
    return folder == null ? null : p.join(folder, 'settings.json');
  }

  static AppSettings load([String? path]) {
    final file = path ?? defaultPath();
    var theme = ThemeChoice.system;
    var recent = <String>[];
    var assistants = true, sharePages = true;
    var hosts = <AssistantHost>[];
    var author = '';
    var darkPages = true;
    if (file != null) {
      try {
        final j = jsonDecode(File(file).readAsStringSync());
        if (j is Map) {
          theme =
              ThemeChoice.values.asNameMap()[j['theme']] ?? ThemeChoice.system;
          recent = [
            for (final r in (j['recent'] as List? ?? const []))
              if (r is String) r,
          ];
          darkPages = j['darkPages'] != false;
          if (j['author'] case final String name) author = name;
          if (j['assistants'] case final Map a) {
            assistants = a['enabled'] != false;
            sharePages = a['sharePages'] != false;
            hosts = [
              for (final h in a['hosts'] as List? ?? const [])
                if (h case {
                  'name': final String name,
                  'keyHash': final String keyHash,
                })
                  (name: name, keyHash: keyHash),
            ];
          }
        }
      } catch (_) {
        // Missing or unreadable: defaults.
      }
    }
    return AppSettings._(
      file,
      theme,
      recent,
      assistants: assistants,
      sharePages: sharePages,
      hosts: hosts,
      author: author,
      darkPages: darkPages,
    );
  }

  ThemeChoice get theme => _theme;
  set theme(ThemeChoice value) {
    if (value == _theme) return;
    _theme = value;
    _save();
  }

  /// Whether the pages go dark with the dark theme, or stay as the file has
  /// them.
  bool get darkPages => _darkPages;
  set darkPages(bool value) {
    if (value == _darkPages) return;
    _darkPages = value;
    _save();
  }

  /// The name the person's comments carry, for whoever reads them in the
  /// file; none when empty, as it is until they say one.
  String get author => _author;
  set author(String value) {
    final name = value.trim();
    if (name == _author) return;
    _author = name;
    _save();
  }

  /// The files opened here, most recent first; ones that are no longer
  /// there are left out.
  List<String> get recent => [
    for (final r in _recent)
      if (File(r).existsSync()) r,
  ];

  void opened(String file) {
    final abs = p.normalize(p.absolute(file));
    _recent = [
      abs,
      for (final r in _recent)
        if (!p.equals(r, abs)) r,
    ].take(12).toList();
    _save();
  }

  void forget(String file) {
    _recent = [
      for (final r in _recent)
        if (!p.equals(r, file)) r,
    ];
    _save();
  }

  // -------------------------------------------------------------------
  // Assistants.

  /// Whether assistants may connect at all (each still needs allowing).
  bool get assistants => _assistants;
  set assistants(bool value) {
    if (value == _assistants) return;
    _assistants = value;
    _save();
  }

  /// Whether connected assistants may see pictures of the pages. (They
  /// read the text either way.)
  bool get sharePages => _sharePages;
  set sharePages(bool value) {
    if (value == _sharePages) return;
    _sharePages = value;
    _save();
  }

  List<AssistantHost> get hosts => List.unmodifiable(_hosts);

  /// The host set up with [key], if any.
  AssistantHost? hostFor(String key) {
    final hash = pairingKeyHash(key);
    for (final h in _hosts) {
      if (h.keyHash == hash) return h;
    }
    return null;
  }

  /// Sets up a host called [name]; returns its pairing key (shown once).
  String addHost(String name) {
    final key = newPairingKey();
    rememberHost(name, key);
    return key;
  }

  void rememberHost(String name, String key) {
    final hash = pairingKeyHash(key);
    _hosts = [
      for (final h in _hosts)
        if (h.keyHash != hash) h,
      (name: name, keyHash: hash),
    ];
    _save();
  }

  void forgetHost(String keyHash) {
    _hosts = [
      for (final h in _hosts)
        if (h.keyHash != keyHash) h,
    ];
    _save();
  }

  void _save() {
    notifyListeners();
    final file = path;
    if (file == null) return;
    try {
      Directory(p.dirname(file)).createSync(recursive: true);
      final tmp = File('$file.tmp')
        ..writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert({
            'theme': _theme.name,
            'darkPages': _darkPages,
            'recent': _recent,
            if (_author.isNotEmpty) 'author': _author,
            'assistants': {
              'enabled': _assistants,
              'sharePages': _sharePages,
              'hosts': [
                for (final h in _hosts) {'name': h.name, 'keyHash': h.keyHash},
              ],
            },
          }),
        );
      tmp.renameSync(file);
    } catch (_) {
      // Preferences are a convenience; never fail an action over them.
    }
  }
}
