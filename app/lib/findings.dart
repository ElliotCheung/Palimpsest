import 'package:palimpsest_core/palimpsest_core.dart';

/// Where one row of a [Finding] was read.
class Source {
  /// The page, from 0.
  final int page;

  /// The words of that page it rests on; none when only the page is said.
  final String? quote;

  /// Where those words stand. Empty when they were not found there, which the
  /// person has to know before they rely on the row.
  final List<Quad> quads;
  const Source(this.page, {this.quote, this.quads = const []});

  bool get doubtful => quote != null && quads.isEmpty;
}

/// A picture of the file that belongs to a [Finding].
typedef FoundPicture = ({
  int page,
  PageDrawing drawing,
  String format,
  int width,
  int height,
});

/// Something an assistant took out of the open file for the person: a table, a
/// text, or some of its pictures. It is kept with the window and not in the
/// file, and is written nowhere until the person saves it.
class Finding {
  /// `f1`, `f2`, …: never used for another one.
  final String id;

  /// The assistant's name.
  final String by;
  final String title;

  /// What the assistant says about it.
  final String? note;

  /// A table: its columns, its rows, and where each row was read.
  final List<String> columns;
  final List<List<String>> rows;
  final List<Source?> sources;

  /// A text, in Markdown.
  final String text;
  final List<FoundPicture> pictures;

  /// Whether the person has opened it.
  bool seen = false;

  Finding({
    required this.id,
    required this.by,
    required this.title,
    this.note,
    this.columns = const [],
    this.rows = const [],
    this.sources = const [],
    this.text = '',
    this.pictures = const [],
  });

  bool get isTable => rows.isNotEmpty;
  bool get isText => !isTable && text.isNotEmpty;

  /// The rows whose words were not found where they are said to stand.
  Set<int> get doubtful => {
    for (final (i, s) in sources.indexed)
      if (s?.doubtful ?? false) i,
  };

  /// The pages it comes from, from 0 and in order.
  List<int> get pages => {
    for (final s in sources) ?s?.page,
    for (final p in pictures) p.page,
  }.toList()..sort();

  /// The table as a file a spreadsheet opens. A cell that a spreadsheet would
  /// take for a formula is written so that it stays text: what it holds came
  /// from a file somebody else may have made.
  String get csv => [
    if (columns.any((c) => c.isNotEmpty)) columns,
    ...rows,
  ].map((row) => row.map(_csvCell).join(',')).join('\r\n');

  /// The table as it is pasted into a spreadsheet or a document.
  String get tabbed => [
    if (columns.any((c) => c.isNotEmpty)) columns,
    ...rows,
  ].map((row) => row.map(_oneLine).map(_plain).join('\t')).join('\n');

  /// What Copy takes along.
  String get copied => isTable ? tabbed : text;

  static String _oneLine(String cell) =>
      cell.replaceAll(RegExp(r'[\t\r\n]+'), ' ').trim();

  static final _formula = RegExp(r'^[=+\-@\t\r]');
  static final _number = RegExp(r'^[+\-]?[\d.,\s]*\d[\d.,\s]*%?$');

  static String _plain(String cell) =>
      _formula.hasMatch(cell) && !_number.hasMatch(cell) ? "'$cell" : cell;

  static String _csvCell(String cell) {
    final safe = _plain(cell);
    return RegExp(r'[",\r\n]').hasMatch(safe) || safe.trim() != safe
        ? '"${safe.replaceAll('"', '""')}"'
        : safe;
  }
}

/// Rows as Markdown writes a table; the first is its head.
String markdownTable(List<List<String>> rows) {
  if (rows.isEmpty) return '';
  String line(List<String> row) =>
      '| ${row.map((c) => c.replaceAll('|', r'\|').replaceAll(RegExp(r'\s+'), ' ').trim()).join(' | ')} |';
  return [
    line(rows.first),
    '|${' --- |' * rows.first.length}',
    for (final row in rows.skip(1)) line(row),
  ].join('\n');
}

/// The text of pages as a document of its own: paragraphs in one piece,
/// headings by the size of their letters, tables as tables.
String markdownOf(List<(PageModel, List<PageTable>)> pages) {
  // The size most of the text is set in.
  final weight = <double, int>{};
  PageTable? around(PageLine line, List<PageTable> tables) {
    final box = line.quad.bounds;
    return tables
        .where(
          (t) => t.box.contains(
            (box.left + box.right) / 2,
            (box.top + box.bottom) / 2,
          ),
        )
        .firstOrNull;
  }

  for (final (model, tables) in pages) {
    for (final line in model.lines) {
      if (around(line, tables) != null) continue;
      final size = (line.size * 2).round() / 2;
      weight[size] = (weight[size] ?? 0) + line.text.length;
    }
  }
  final body = weight.isEmpty
      ? 1000.0
      : weight.entries.reduce((a, b) => b.value > a.value ? b : a).key;
  String headed(String text, double size) {
    if (text.length > 160) return text;
    final by = size / body;
    return by >= 1.5
        ? '# $text'
        : by >= 1.25
        ? '## $text'
        : by >= 1.1 && !text.endsWith('.')
        ? '### $text'
        : text;
  }

  final out = <String>[];
  for (final (model, tables) in pages) {
    final written = <PageTable>{};
    final done = <int>{};
    for (final line in model.lines) {
      final table = around(line, tables);
      if (table != null) {
        if (written.add(table)) out.add(markdownTable(table.rows));
        continue;
      }
      if (done.contains(line.line)) continue;
      final para = model.paraOf(line);
      done.addAll(para?.lines ?? const []);
      final text = (para?.text ?? line.text)
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (text.isNotEmpty) out.add(headed(text, line.size));
    }
  }
  return out.join('\n\n');
}
