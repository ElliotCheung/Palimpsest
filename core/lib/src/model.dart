/// What the engine answers with, as plain values. Places on a page are in
/// points (1/72 inch) from the page's top left corner, as the page is seen.
library;

import 'dart:math' as math;

typedef Json = Map<String, dynamic>;

double _d(Object? v) => (v as num).toDouble();
List<double> _doubles(Object? v) => [for (final n in v as List) _d(n)];

/// An upright rectangle on a page.
class Box {
  final double left, top, right, bottom;
  const Box(this.left, this.top, this.right, this.bottom);
  factory Box.fromJson(Object? j) {
    final v = _doubles(j);
    return Box(v[0], v[1], v[2], v[3]);
  }
  double get width => right - left;
  double get height => bottom - top;
  bool contains(double x, double y) =>
      x >= left && x <= right && y >= top && y <= bottom;
  List<double> toJson() => [left, top, right, bottom];
  @override
  String toString() => 'Box($left, $top, $right, $bottom)';
}

/// Four corners, for text that may be turned: upper left, upper right, lower
/// right, lower left, as the text reads.
class Quad {
  final List<double> points;
  const Quad(this.points);
  factory Quad.fromJson(Object? j) => Quad(_doubles(j));

  Box get bounds {
    var l = points[0], t = points[1], r = points[0], b = points[1];
    for (var i = 2; i < 8; i += 2) {
      if (points[i] < l) l = points[i];
      if (points[i] > r) r = points[i];
      if (points[i + 1] < t) t = points[i + 1];
      if (points[i + 1] > b) b = points[i + 1];
    }
    return Box(l, t, r, b);
  }

  /// Whether ([x], [y]) lies inside, whichever way the quad is turned.
  bool contains(double x, double y) {
    bool? side;
    for (var i = 0; i < 4; i++) {
      final ax = points[i * 2], ay = points[i * 2 + 1];
      final bx = points[(i * 2 + 2) % 8], by = points[(i * 2 + 3) % 8];
      final cross = (bx - ax) * (y - ay) - (by - ay) * (x - ax);
      if (cross == 0) continue;
      if (side == null) {
        side = cross > 0;
      } else if (side != (cross > 0)) {
        return false;
      }
    }
    return true;
  }
}

/// What is known of an open file. A [locked] file has only its path until
/// its password is given.
class DocInfo {
  final int doc;
  final String path;
  final bool locked;
  final List<(double, double)> sizes;
  final String title, author, producer, creator, format, encryption;
  final bool encrypted, restricted, repaired, xfa;

  /// What may be done now. All true unless the file is protected and was
  /// not opened with its owner password.
  final bool mayPrint, mayCopy, mayChange, mayFill, mayUnprotect;

  /// Whether comments may be made, and the contents changed.
  final bool mayComment, mayArrange;

  /// The name the PDF gives itself, or nothing: it stays the same when the
  /// file is moved or saved again.
  final String id;
  final int fields;
  final int revision;
  final bool changed, canUndo, canRedo;

  const DocInfo({
    required this.doc,
    required this.path,
    required this.locked,
    this.sizes = const [],
    this.title = '',
    this.author = '',
    this.producer = '',
    this.creator = '',
    this.format = '',
    this.encryption = '',
    this.encrypted = false,
    this.restricted = false,
    this.mayPrint = true,
    this.mayCopy = true,
    this.mayChange = true,
    this.mayFill = true,
    this.mayUnprotect = true,
    this.mayComment = true,
    this.mayArrange = true,
    this.id = '',
    this.repaired = false,
    this.xfa = false,
    this.fields = 0,
    this.revision = 0,
    this.changed = false,
    this.canUndo = false,
    this.canRedo = false,
  });

  int get pages => sizes.length;

  factory DocInfo.fromJson(Json j) => DocInfo(
    doc: j['doc'] as int,
    path: j['path'] as String? ?? '',
    locked: j['locked'] == true,
    sizes: [
      for (final s in (j['sizes'] as List? ?? const []))
        (_d((s as List)[0]), _d(s[1])),
    ],
    title: j['title'] as String? ?? '',
    author: j['author'] as String? ?? '',
    producer: j['producer'] as String? ?? '',
    creator: j['creator'] as String? ?? '',
    format: j['format'] as String? ?? '',
    encryption: j['encryption'] as String? ?? '',
    encrypted: j['encrypted'] == true,
    restricted: j['restricted'] == true,
    mayPrint: j['mayPrint'] != false,
    mayCopy: j['mayCopy'] != false,
    mayChange: j['mayChange'] != false,
    mayFill: j['mayFill'] != false,
    mayUnprotect: j['mayUnprotect'] != false,
    mayComment: j['mayComment'] != false,
    mayArrange: j['mayArrange'] != false,
    id: j['id'] as String? ?? '',
    repaired: j['repaired'] == true,
    xfa: j['xfa'] == true,
    fields: j['fields'] as int? ?? 0,
    revision: j['revision'] as int? ?? 0,
    changed: j['changed'] == true,
    canUndo: j['canUndo'] == true,
    canRedo: j['canRedo'] == true,
  );
}

/// One line of text on a page, as it can be edited.
class PageLine {
  final int line, block;
  final Quad quad;
  final String text, font;
  final double size;

  /// Whether its text can be changed; [why] says why not.
  final bool editable;
  final String? why;

  /// Whether the line runs to the right margin its neighbours share (a line
  /// of a justified paragraph).
  final bool full;

  /// Where a caret stands before each character and after the last, along
  /// the line from its start, in points. Empty unless asked for.
  final List<double> carets;

  /// What its letters are set in, stretch by stretch from its start. Empty
  /// unless asked for.
  final List<LineFont> fonts;

  /// The paragraph the line is in ([PageModel.paras]); -1 unless asked for.
  final int para;

  const PageLine({
    required this.line,
    required this.block,
    required this.quad,
    required this.text,
    required this.font,
    required this.size,
    required this.editable,
    required this.full,
    this.why,
    this.carets = const [],
    this.fonts = const [],
    this.para = -1,
  });

  /// The way the line runs: a step of one point along its foot.
  (double, double) get _way {
    final p = quad.points; // upper left, upper right, lower right, lower left
    final dx = p[4] - p[6], dy = p[5] - p[7];
    final length = math.sqrt(dx * dx + dy * dy);
    return length > 0 ? (dx / length, dy / length) : (dx, dy);
  }

  /// Where a caret before character [index] is drawn: its foot and its head
  /// on the page, as (x, y, x, y).
  (double, double, double, double) caret(int index) {
    final p = quad.points;
    final (dx, dy) = _way;
    final double along;
    if (carets.isEmpty) {
      along = 0;
    } else if (index < carets.length) {
      along = carets[index < 0 ? 0 : index];
    } else {
      // Past what the line shows: spaces typed at its end.
      along = carets.last + (index - carets.length + 1) * 0.28 * size;
    }
    return (
      p[6] + dx * along,
      p[7] + dy * along,
      p[0] + dx * along,
      p[1] + dy * along,
    );
  }

  /// The caret place nearest to ([x], [y]).
  int caretNear(double x, double y) {
    if (carets.isEmpty) return 0;
    final p = quad.points;
    final (dx, dy) = _way;
    final along = (x - p[6]) * dx + (y - p[7]) * dy;
    var best = 0;
    for (var i = 1; i < carets.length; i++) {
      if ((carets[i] - along).abs() < (carets[best] - along).abs()) best = i;
    }
    return best;
  }

  factory PageLine.fromJson(Json j) => PageLine(
    line: j['line'] as int,
    block: j['block'] as int? ?? -1,
    quad: Quad.fromJson(j['quad']),
    text: j['text'] as String? ?? '',
    font: j['font'] as String? ?? '',
    size: _d(j['size'] ?? 0),
    editable: j['editable'] == true,
    full: j['full'] == true,
    why: j['why'] as String?,
    carets: j['carets'] == null ? const [] : _doubles(j['carets']),
    fonts: [
      for (final f in j['fonts'] as List? ?? const [])
        LineFont.fromJson(f as Json),
    ],
    para: j['para'] as int? ?? -1,
  );
}

/// What letters of a line are set in, from character [from] of its text on.
class LineFont {
  final int from;
  final String font;
  final double size;
  final bool bold, italic;
  const LineFont(this.from, this.font, this.size, this.bold, this.italic);
  factory LineFont.fromJson(Json j) => LineFont(
    j['from'] as int,
    j['font'] as String? ?? '',
    _d(j['size'] ?? 0),
    j['bold'] == true,
    j['italic'] == true,
  );
}

/// One place a paragraph stands in: a column of a page.
class ParaPart {
  final int page;

  /// Its first line, counted in [PagePara.lines].
  final int from;

  /// The block its text is set to: as wide as its lines may get, and as high
  /// as they are.
  final Box box;

  /// Whether the person let the text of the part before it run on in this
  /// one: a block of its own, with its own width, wherever it stands.
  final bool linked;
  const ParaPart(this.page, this.from, this.box, {this.linked = false});
  factory ParaPart.fromJson(Json j) => ParaPart(
    j['page'] as int,
    j['from'] as int,
    Box.fromJson(j['box']),
    linked: j['linked'] == true,
  );
}

/// Lines that read on from one to the next. Text typed into one of them can
/// move its words to the lines after it.
class PagePara {
  /// The lines in the order they are read, each by its number on its own
  /// page ([PageModel.lines]).
  final List<int> lines;

  /// The page of each of [lines]. Empty in a [PageModel], which has only
  /// what stands on its own page.
  final List<int> pages;

  /// The paragraph as it reads: where a line ends there is a space, or
  /// nothing when a word goes on.
  final String text;

  /// Where each line's text starts in [text], and how much of it the line
  /// shows.
  final List<int> at, len;

  /// False when a change stays inside its line (a table row, a formula).
  final bool wraps;

  /// For a paragraph cut by the foot of a column, which goes on at the head
  /// of the next one: how many of [lines] stand in the column it starts in.
  /// 0 for a paragraph that stands in one place.
  final int split;

  /// The same for one that stands in more than two places on its page: where
  /// each but the first starts, counted in [lines]. Empty for any other.
  final List<int> starts;

  /// The places it stands in, one after the other, when it was asked for by
  /// itself (`paragraph`) and can be given another shape.
  final List<ParaPart> parts;

  /// Why it can be given no other shape, nor split or joined; null when it
  /// can, or when that was not asked.
  final String? fixed;
  const PagePara({
    required this.lines,
    required this.text,
    required this.at,
    required this.len,
    required this.wraps,
    this.pages = const [],
    this.split = 0,
    this.starts = const [],
    this.parts = const [],
    this.fixed,
  });

  /// No paragraph at all: what is left of one when all its text went.
  static const none = PagePara(
    lines: [],
    text: '',
    at: [],
    len: [],
    wraps: false,
  );

  factory PagePara.fromJson(Json j) => PagePara(
    lines: (j['lines'] as List).cast<int>(),
    pages: (j['pages'] as List? ?? const []).cast<int>(),
    text: j['text'] as String? ?? '',
    at: (j['at'] as List).cast<int>(),
    len: (j['len'] as List).cast<int>(),
    wraps: j['wraps'] != false,
    split: j['split'] as int? ?? 0,
    starts: (j['starts'] as List? ?? const []).cast<int>(),
    parts: [
      for (final p in j['boxes'] as List? ?? const [])
        ParaPart.fromJson(p as Json),
    ],
    fixed: j['fixed'] as String?,
  );

  /// The numbers its lines have on [page], each with its place in [lines].
  Iterable<(int slot, int line)> on(int page) sync* {
    for (var slot = 0; slot < lines.length; slot++) {
      if (pages.isEmpty || pages[slot] == page) yield (slot, lines[slot]);
    }
  }

  /// Which of [parts] its line number [slot] stands in; -1 when they are not
  /// known.
  int partAt(int slot) => parts.lastIndexWhere((p) => p.from <= slot);

  /// The lines that stand in part number [part]: from the first of them up
  /// to, but not with, the second, counted in [lines].
  (int from, int to) linesOf(int part) => (
    parts[part].from,
    part + 1 < parts.length ? parts[part + 1].from : lines.length,
  );

  /// This paragraph with the [parts] of [read]: the same lines, asked for by
  /// themselves. As it is when those are other lines.
  PagePara inBlocksOf(PagePara read) {
    var same =
        lines.length == read.lines.length && pages.length == read.pages.length;
    for (var k = 0; same && k < pages.length; k++) {
      same = lines[k] == read.lines[k] && pages[k] == read.pages[k];
    }
    return !same
        ? this
        : PagePara(
            lines: lines,
            pages: pages,
            text: text,
            at: at,
            len: len,
            wraps: wraps,
            split: split,
            starts: starts,
            parts: read.parts,
            fixed: read.fixed,
          );
  }

  /// The lines that stand together with [line]: all of them, or those of
  /// its column or its block when the paragraph stands in several.
  List<int> partOf(int line) {
    final at = lines.indexOf(line);
    var from = 0, to = lines.length;
    for (final start in starts.isEmpty ? [split] : starts) {
      if (start <= 0 || start >= lines.length) continue;
      if (start <= at) from = start;
      if (start > at && start < to) to = start;
    }
    return lines.sublist(from, to);
  }

  /// The part that part number [part] goes on in because the person linked
  /// the two, and the one it goes on from so; -1 when there is none.
  int blockAfter(int part) =>
      part < 0 ? -1 : parts.indexWhere((p) => p.linked, part + 1);
  int blockBefore(int part) {
    final own = part < 0 ? -1 : parts.lastIndexWhere((p) => p.linked, part);
    return own < 0 ? -1 : own - 1;
  }

  /// Which of its lines the place [offset] of [text] is on (counted from 0),
  /// and how many characters into that line.
  (int, int) placeOf(int offset) {
    if (lines.isEmpty) return (0, 0);
    var slot = 0;
    for (var k = 1; k < at.length; k++) {
      if (at[k] <= offset) slot = k;
    }
    final index = offset - at[slot];
    return (slot, index < 0 ? 0 : (index > len[slot] ? len[slot] : index));
  }

  /// The place in [text] of character [index] of its line number [slot].
  int offsetOf(int slot, int index) =>
      at[slot] + (index < 0 ? 0 : (index > len[slot] ? len[slot] : index));
}

/// A picture, or a drawing kept as one piece, placed on a page.
class PageDrawing {
  final int drawing;

  /// `image` for a picture that can be replaced, `figure` for a drawing
  /// that can only be moved or removed.
  final String kind;
  final Quad quad;
  final int width, height;
  const PageDrawing({
    required this.drawing,
    required this.kind,
    required this.quad,
    required this.width,
    required this.height,
  });
  bool get isImage => kind == 'image';
  factory PageDrawing.fromJson(Json j) => PageDrawing(
    drawing: j['drawing'] as int,
    kind: j['kind'] as String? ?? 'figure',
    quad: Quad.fromJson(j['quad']),
    width: (j['width'] as num? ?? 0).toInt(),
    height: (j['height'] as num? ?? 0).toInt(),
  );
}

/// Lines that belong together: a paragraph, a heading.
class PageBlock {
  final int block;
  final Box box;
  final List<int> lines;
  const PageBlock(this.block, this.box, this.lines);
  factory PageBlock.fromJson(Json j) => PageBlock(
    j['block'] as int,
    Box.fromJson(j['box']),
    (j['lines'] as List).cast<int>(),
  );
}

/// A table on a page: its rows from the head down, each with a cell for every
/// column.
class PageTable {
  final Box box;
  final List<List<String>> rows;
  const PageTable(this.box, this.rows);
  factory PageTable.fromJson(Json j) => PageTable(Box.fromJson(j['box']), [
    for (final row in j['rows'] as List)
      [for (final cell in row as List) cell as String],
  ]);
}

/// What can be edited on one page. [revision] changes whenever the page
/// does; a change sent with an old one is refused as stale.
class PageModel {
  final int page, revision;
  final List<PageLine> lines;
  final List<PageDrawing> drawings;
  final List<PageBlock> blocks;

  /// The paragraphs; empty unless asked for.
  final List<PagePara> paras;
  const PageModel({
    required this.page,
    required this.revision,
    required this.lines,
    required this.drawings,
    required this.blocks,
    this.paras = const [],
  });
  factory PageModel.fromJson(Json j) => PageModel(
    page: j['page'] as int,
    revision: j['revision'] as int,
    lines: [for (final l in j['lines'] as List) PageLine.fromJson(l as Json)],
    drawings: [
      for (final d in j['drawings'] as List) PageDrawing.fromJson(d as Json),
    ],
    blocks: [
      for (final b in j['blocks'] as List) PageBlock.fromJson(b as Json),
    ],
    paras: [
      for (final p in j['paras'] as List? ?? const [])
        PagePara.fromJson(p as Json),
    ],
  );

  /// The paragraph [line] is in, when the page was read with its paragraphs.
  PagePara? paraOf(PageLine line) =>
      line.para >= 0 && line.para < paras.length ? paras[line.para] : null;

  /// The line at ([x], [y]), if any.
  PageLine? lineAt(double x, double y) {
    for (final l in lines) {
      if (l.quad.contains(x, y)) return l;
    }
    return null;
  }

  /// The topmost drawing at ([x], [y]), if any.
  PageDrawing? drawingAt(double x, double y) {
    for (final d in drawings.reversed) {
      if (d.quad.contains(x, y)) return d;
    }
    return null;
  }
}

/// What came of changing a line's text.
class EditResult {
  /// False when the text was already that.
  final bool changed;

  /// `same`: the line is as wide as before. `kept`: its right edge stayed,
  /// the spaces took up the difference. `moved`: its end moved by [width].
  final String edge;
  final double width;
  final int revision, line;
  final String text;

  /// The font the new characters are set in, when it is not the file's own
  /// ([fontSame] says whether it is the same typeface from this computer).
  final String? font;
  final bool fontSame;

  const EditResult({
    required this.changed,
    required this.edge,
    required this.width,
    required this.revision,
    required this.line,
    required this.text,
    this.font,
    this.fontSame = true,
  });

  factory EditResult.fromJson(Json j) => EditResult(
    changed: j['changed'] == true,
    edge: j['edge'] as String? ?? 'same',
    width: _d(j['width'] ?? 0),
    revision: j['revision'] as int? ?? 0,
    line: j['line'] as int? ?? -1,
    text: j['text'] as String? ?? '',
    font: (j['font'] as Json?)?['name'] as String?,
    fontSame: (j['font'] as Json?)?['same'] != false,
  );

  /// What the person should know about the change, in a sentence; null
  /// when there is nothing to say.
  String? get note {
    final parts = <String>[
      if (font != null && !fontSame)
        'The file does not carry these characters, so they are set in $font, '
            'which may look a little different.',
      if (edge == 'moved' && width.abs() >= 0.5)
        'The line now ends ${width.abs().toStringAsFixed(1)} pt '
            '${width > 0 ? 'further right' : 'further left'}.',
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }
}

/// What came of giving a paragraph another shape (`shape`), of making two of
/// it (`split`), or of making it one with the paragraph next to it (`join`).
class ParaChange {
  /// False when it was that way already.
  final bool changed;

  /// The paragraph as it stands now; the second one, where one was split.
  final PagePara para;

  /// The first one, where one was split.
  final PagePara? first;

  /// The place in [para]'s text where the second starts.
  final int at;

  /// What the person should know about how it came out, in a sentence.
  final String? note;

  /// Whether it stands on something else of the page now.
  final bool touches;
  final int revision;

  /// The pages it reached ([touchedPages]).
  final List<int>? touched;

  const ParaChange({
    required this.changed,
    required this.para,
    required this.revision,
    this.first,
    this.at = 0,
    this.note,
    this.touches = false,
    this.touched,
  });

  factory ParaChange.fromJson(Json j) => ParaChange(
    changed: j['changed'] == true,
    para: PagePara.fromJson(j['para'] as Json),
    first: switch (j['first']) {
      final Json first => PagePara.fromJson(first),
      _ => null,
    },
    at: j['at'] as int? ?? 0,
    note: j['note'] as String?,
    touches: j['touches'] == true,
    revision: j['revision'] as int? ?? 0,
    touched: touchedPages(j),
  );
}

/// The pages that a change reached, as the engine's answer to it says: those
/// to read and to draw again. Null when any page may have changed.
List<int>? touchedPages(Json answer) =>
    (answer['touched'] as List?)?.cast<int>();

/// Whether links, of any page, or entries of the contents lead elsewhere
/// since a change: they go with the words they lead to.
bool leadsMoved(Json answer) => answer['leads'] == true;

/// The steps taken on a document and where it stands among them.
class History {
  final List<String> steps;
  final int position, revision;
  final bool canUndo, canRedo, changed;
  const History({
    required this.steps,
    required this.position,
    required this.revision,
    required this.canUndo,
    required this.canRedo,
    required this.changed,
  });
  factory History.fromJson(Json j) => History(
    steps: (j['steps'] as List? ?? const []).cast<String>(),
    position: j['position'] as int? ?? 0,
    revision: j['revision'] as int? ?? 0,
    canUndo: j['canUndo'] == true,
    canRedo: j['canRedo'] == true,
    changed: j['changed'] == true,
  );
}

/// One place the searched words were found.
class SearchHit {
  final int page;
  final List<Quad> quads;
  const SearchHit(this.page, this.quads);
  factory SearchHit.fromJson(Json j) => SearchHit(j['page'] as int, [
    for (final q in j['quads'] as List) Quad.fromJson(q),
  ]);
}

/// A link on a page: to another page ([page], [y]) or to an address
/// ([uri]).
class PageLink {
  final Box box;
  final int? page;
  final double y;
  final String? uri;

  /// Its number among the annotations of its page, to change it by; -1 when
  /// it is not known.
  final int link;

  /// The lines it lies over: [box] alone, or a box for each.
  final List<Box> boxes;
  PageLink({
    required this.box,
    this.page,
    this.y = 0,
    this.uri,
    this.link = -1,
    List<Box>? boxes,
  }) : boxes = boxes ?? [box];

  bool contains(double x, double y) => boxes.any((b) => b.contains(x, y));

  factory PageLink.fromJson(Json j) => PageLink(
    box: Box.fromJson(j['box']),
    link: j['link'] as int? ?? -1,
    boxes: j['boxes'] == null
        ? null
        : [for (final b in j['boxes'] as List) Box.fromJson(b)],
    page: j['page'] as int?,
    y: _d(j['y'] ?? 0),
    uri: j['uri'] as String?,
  );
}

/// An entry of the document's own table of contents.
class OutlineItem {
  final String title;
  final int page;
  final double y;

  /// Its number in the file, to change it by; 0 when it cannot be changed.
  final int entry;
  final List<OutlineItem> children;
  const OutlineItem({
    required this.title,
    required this.page,
    this.y = 0,
    this.entry = 0,
    this.children = const [],
  });
  factory OutlineItem.fromJson(Json j) => OutlineItem(
    title: j['title'] as String? ?? '',
    page: j['page'] as int? ?? -1,
    y: _d(j['y'] ?? 0),
    entry: j['entry'] as int? ?? 0,
    children: [
      for (final c in j['children'] as List? ?? const [])
        OutlineItem.fromJson(c as Json),
    ],
  );

  /// How many entries stand under it, with all of theirs.
  int get under => children.fold(0, (n, c) => n + 1 + c.under);

  /// It and all those under it, in the order they are listed.
  Iterable<OutlineItem> get all sync* {
    yield this;
    for (final c in children) {
      yield* c.all;
    }
  }
}

/// What was answered to a comment, or the comment's own words.
typedef Remark = ({String text, String author, DateTime? at});

Remark _remark(Json j) => (
  text: (j['text'] as String? ?? '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n'),
  author: j['author'] as String? ?? '',
  at: j['at'] == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch((j['at'] as int) * 1000),
);

/// What a reader put over a page: words marked in a colour, underlined or
/// struck out, a note, or something another program drew there.
class PageComment {
  final int page;

  /// Its number among the annotations of its page, to change it by.
  final int comment;

  /// highlight, underline, strike, squiggly, note, box, drawing, stamp,
  /// insertion or attachment.
  final String kind;
  final Box box;

  /// The lines it lies over: [box] alone, or a box for each.
  final List<Box> boxes;

  /// What it says, who says it and when.
  final Remark says;

  /// The words it marks.
  final String words;

  /// Red, green and blue from 0 to 1; null when it has no colour.
  final (double, double, double)? color;
  final List<Remark> answers;

  /// Whether it can be moved, coloured and removed, and whether what it says
  /// can be changed.
  final bool mayChange, mayWrite;

  PageComment({
    required this.page,
    required this.comment,
    required this.kind,
    required this.box,
    List<Box>? boxes,
    this.says = (text: '', author: '', at: null),
    this.words = '',
    this.color,
    this.answers = const [],
    this.mayChange = true,
    this.mayWrite = true,
  }) : boxes = boxes ?? [box];

  String get text => says.text;

  /// Whether it lies over words, as a line or a colour.
  bool get marks =>
      const {'highlight', 'underline', 'strike', 'squiggly'}.contains(kind);

  bool contains(double x, double y) => boxes.any((b) => b.contains(x, y));

  factory PageComment.fromJson(Json j) => PageComment(
    page: j['page'] as int,
    comment: j['comment'] as int,
    kind: j['kind'] as String,
    box: Box.fromJson(j['box']),
    boxes: j['boxes'] == null
        ? null
        : [for (final b in j['boxes'] as List) Box.fromJson(b)],
    says: _remark(j),
    words: j['words'] as String? ?? '',
    color: switch (j['color']) {
      [final num r, final num g, final num b] => (
        r.toDouble(),
        g.toDouble(),
        b.toDouble(),
      ),
      _ => null,
    },
    answers: [
      for (final a in j['answers'] as List? ?? const []) _remark(a as Json),
    ],
    mayChange: j['mayChange'] != false,
    mayWrite: j['mayWrite'] != false,
  );
}

/// A form field on a page.
class PdfField {
  final int widget;

  /// text, checkbox, radio, combo, list, button or signature.
  final String type;
  final String name, label, value;
  final Box box;
  final bool readOnly, on, multiline, secret, typed;
  final int max;
  final List<String> options;

  const PdfField({
    required this.widget,
    required this.type,
    required this.name,
    required this.label,
    required this.box,
    this.value = '',
    this.readOnly = false,
    this.on = false,
    this.multiline = false,
    this.secret = false,
    this.typed = false,
    this.max = 0,
    this.options = const [],
  });

  /// Whether it can be filled in here.
  bool get fillable =>
      !readOnly &&
      const {'text', 'checkbox', 'radio', 'combo', 'list'}.contains(type);

  factory PdfField.fromJson(Json j) => PdfField(
    widget: j['widget'] as int,
    type: j['type'] as String? ?? 'text',
    name: j['name'] as String? ?? '',
    label: j['label'] as String? ?? '',
    box: Box.fromJson(j['box']),
    value: j['value'] as String? ?? '',
    readOnly: j['readOnly'] == true,
    on: j['on'] == true,
    multiline: j['multiline'] == true,
    secret: j['secret'] == true,
    typed: j['typed'] == true,
    max: (j['max'] as num? ?? 0).toInt(),
    options: (j['options'] as List? ?? const []).cast<String>(),
  );
}
