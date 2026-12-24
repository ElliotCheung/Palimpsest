import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A place in a file that the person wants to find again: a page, or a height
/// on it.
class Bookmark {
  final int page;
  final double? y;
  final String name;
  const Bookmark(this.page, this.name, [this.y]);
}

/// The bookmarks of the files read here. They are the person's own and not
/// the file's: kept beside the settings, so that a file nobody may change can
/// have them too, and none of them goes along when a file is passed on. (What
/// other readers call bookmarks is the contents of a PDF.)
class BookmarkStore {
  /// Where they are kept; in memory only when null.
  final String? path;
  BookmarkStore(this.path);

  /// In memory only (tests).
  BookmarkStore.memory() : path = null;

  List<Map<String, dynamic>> _files = [];

  /// Read again each time: another window may have written them.
  void _read() {
    final file = path;
    if (file == null) return;
    try {
      final j = jsonDecode(File(file).readAsStringSync());
      _files = [
        for (final f in (j as Map)['files'] as List)
          if (f is Map<String, dynamic> && f['path'] is String) f,
      ];
    } catch (_) {
      // Missing or unreadable: what this window knows of.
    }
  }

  /// What is kept of the file at [at]. One that was moved is known by the
  /// name the PDF gives itself ([id]), when nothing is left where it was.
  Map<String, dynamic>? _find(String at, String id) {
    for (final f in _files) {
      if (p.equals(f['path'] as String, at)) return f;
    }
    if (id.isEmpty) return null;
    for (final f in _files) {
      if (f['id'] == id && !File(f['path'] as String).existsSync()) return f;
    }
    return null;
  }

  /// The bookmarks of the file at [at], in the order of its pages.
  List<Bookmark> of(String at, String id) {
    _read();
    return [
      for (final m in _find(at, id)?['marks'] as List? ?? const [])
        if (m case {'page': final int page, 'name': final String name})
          Bookmark(page, name, (m['y'] as num?)?.toDouble()),
    ];
  }

  /// Keeps [marks] for the file at [at], in place of those it had.
  void keep(String at, String id, List<Bookmark> marks) {
    _read();
    final had = _find(at, id);
    _files = [
      if (marks.isNotEmpty)
        {
          'path': p.normalize(p.absolute(at)),
          if (id.isNotEmpty) 'id': id,
          'marks': [
            for (final m in marks) {'page': m.page, 'y': ?m.y, 'name': m.name},
          ],
        },
      for (final f in _files)
        if (!identical(f, had)) f,
    ];
    final file = path;
    if (file == null) return;
    try {
      Directory(p.dirname(file)).createSync(recursive: true);
      File('$file.tmp')
        ..writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert({'files': _files}),
        )
        ..renameSync(file);
    } catch (_) {
      // They stand in this window all the same.
    }
  }
}
