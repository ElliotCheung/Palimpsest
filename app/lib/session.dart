import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import 'bookmarks.dart';
import 'engine.dart';
import 'findings.dart';

/// What a click on the page does: [read] selects text, follows links and
/// fills in forms; [edit] puts a caret in the text to type there; [move]
/// picks a paragraph or a picture up, to drag it to another place.
enum Tool { read, edit }

/// The author of a change the person made themselves.
const you = 'you';

/// A place in the text of the paragraph that [line] of [page] is in.
typedef TextPlace = ({int page, int line, int at});

/// One step taken on the document, as the window words it.
class StepNote {
  /// What was done: "Changed text".
  final String what;

  /// [you], or the name of the assistant that suggested it.
  final String by;
  final int? page;

  /// For a step taken while typing: where the caret was, on the pages as they
  /// were before it and as they are with it. The typing goes on there when
  /// the step is taken back, or put back.
  final TextPlace? before, after;
  const StepNote(
    this.what, {
    this.by = you,
    this.page,
    this.before,
    this.after,
  });

  /// "Changed text on page 3".
  String get words => page == null ? what : '$what on page ${page! + 1}';
}

/// What is picked on a page.
sealed class Picked {
  int get page;
}

/// A line of text, picked to be changed, moved or removed.
class PickedLine extends Picked {
  @override
  final int page;
  final PageLine line;
  PickedLine(this.page, this.line);
}

/// A picture or drawing, picked to be moved, replaced or removed.
class PickedDrawing extends Picked {
  @override
  final int page;
  final PageDrawing drawing;
  PickedDrawing(this.page, this.drawing);
}

/// Lines of text picked together, to be moved, removed or set to another
/// width and height: a paragraph, or one line of it.
class PickedBlock extends Picked {
  @override
  final int page;
  final List<PageLine> lines;

  /// The line that was clicked: the one that stays picked when the
  /// paragraph is narrowed to a line.
  final PageLine at;

  /// Whether it is one line picked out of a longer paragraph.
  final bool narrowed;

  /// All of the paragraph, over its columns and pages, with the blocks it
  /// is set to. Null until the engine has said ([DocSession.pick] asks).
  final PagePara? para;

  /// What the person should know about the shape it was given.
  final String? note;

  PickedBlock(
    this.page,
    this.lines,
    this.at, {
    this.narrowed = false,
    this.para,
    this.note,
  });

  /// The paragraph [line] of page [m] is in. Of one that goes on in the next
  /// column, the part in the column of [line]: the two stand apart, and move
  /// apart.
  factory PickedBlock.of(PageModel m, PageLine line) {
    final lines = [
      if (m.paraOf(line) case final para?)
        for (final i in para.partOf(line.line))
          if (i < m.lines.length) m.lines[i],
    ];
    return PickedBlock(m.page, lines.isEmpty ? [line] : lines, line);
  }

  /// Whether it is a paragraph of several lines, here or elsewhere.
  bool get whole =>
      !narrowed && (lines.length > 1 || (para?.lines.length ?? 1) > 1);

  /// Which line of [para] was clicked, counted from 0; -1 when that is not
  /// known.
  int get slot {
    if (para case final para?) {
      for (final (slot, line) in para.on(page)) {
        if (line == at.line) return slot;
      }
    }
    return -1;
  }

  /// Which of the paragraph's parts this is: a block that can be given
  /// another width and height. -1 when it cannot, or is not known to.
  int get part => narrowed || slot < 0 ? -1 : para!.partAt(slot);

  /// The upright box around all of it.
  Box get box => boxAround([for (final l in lines) l.quad.bounds]);
}

/// Several things of a page picked together: lines of text, all of each block,
/// and pictures. They are moved and removed as one.
class PickedSeveral extends Picked {
  @override
  final int page;
  final List<PageLine> lines;
  final List<PageDrawing> drawings;

  /// How many blocks and pictures they are.
  final int things;
  PickedSeveral(this.page, this.lines, this.drawings, this.things);

  /// The upright box around all of them.
  Box get box => boxAround([
    for (final l in lines) l.quad.bounds,
    for (final d in drawings) d.quad.bounds,
  ]);

  /// [lines] and [drawings] picked together; the one thing it is, where it is
  /// only one, and null for nothing.
  static Picked? of(
    int page,
    List<PageLine> lines,
    List<PageDrawing> drawings,
    PageModel? model,
  ) {
    if (lines.isEmpty && drawings.isEmpty) return null;
    if (lines.isEmpty && drawings.length == 1) {
      return PickedDrawing(page, drawings.single);
    }
    final starts = {
      for (final l in lines)
        model == null ? l.line : PickedBlock.of(model, l).lines.first.line,
    };
    if (drawings.isEmpty && starts.length == 1 && model != null) {
      final block = PickedBlock.of(model, lines.first);
      return lines.length < block.lines.length
          ? PickedBlock(page, [lines.first], lines.first, narrowed: true)
          : block;
    }
    return PickedSeveral(
      page,
      lines,
      drawings,
      starts.length + drawings.length,
    );
  }
}

/// The box around all of [boxes], of which there is at least one.
Box boxAround(Iterable<Box> boxes) => boxes.reduce(
  (a, b) => Box(
    math.min(a.left, b.left),
    math.min(a.top, b.top),
    math.max(a.right, b.right),
    math.max(a.bottom, b.bottom),
  ),
);

/// Something chosen to be put on a page, which waits for the click that
/// says where.
sealed class Placing {
  const Placing();
}

/// New text: a click starts it there, a drag gives it a width to wrap to.
class PlacingText extends Placing {
  /// What it says to begin with: words that were copied and are put in.
  final String words;
  const PlacingText([this.words = '']);
}

/// A picture from [file]. A [signature] is the person's own, drawn or
/// chosen by them; it goes on the page as a picture.
class PlacingPicture extends Placing {
  final String file;
  final bool signature;

  /// Whether [file] was written only for this (a signature just drawn): it
  /// is deleted once it is on the page, or when it is let go.
  final bool temporary;
  const PlacingPicture(
    this.file, {
    this.signature = false,
    this.temporary = false,
  });
}

/// Where a link leads: an address outside the file ([uri]), or a height on one
/// of its pages.
typedef LinkAim = ({String? uri, int? page, double? y});

/// What a link lies over on one page: a box for each line.
typedef LinkPlace = ({int page, List<Box> boxes});

/// The place in the file a link is to lead to: the next click says it.
class PlacingAim extends Placing {
  /// What is done with the place once it is known.
  final Future<void> Function(int page, double y) put;
  const PlacingAim(this.put);
}

/// The block that the text of [from] is to run on in: the next click says
/// which one, or where a new one goes.
class PlacingBlock extends Placing {
  final PickedBlock from;
  const PlacingBlock(this.from);
}

/// Words to be marked as a comment: each drag over some marks them, until it is
/// put away.
class PlacingMark extends Placing {
  /// highlight, underline or strike.
  final String kind;
  const PlacingMark(this.kind);
}

/// A note: the next click says where.
class PlacingNote extends Placing {
  const PlacingNote();
}

/// New text being typed where there was none: where it starts and how it
/// is set.
class NewText {
  final double x, y;

  /// The width its words are set to; one line when null.
  final double? width;

  /// A font family of this computer; like the page's own text when null.
  String? font;
  double size;
  bool bold, italic;
  NewText(
    this.x,
    this.y, {
    this.width,
    this.font,
    required this.size,
    this.bold = false,
    this.italic = false,
  });
}

/// A form field, picked to be filled in.
class PickedField extends Picked {
  @override
  final int page;
  final PdfField field;
  PickedField(this.page, this.field);
}

/// Text selected for reading and copying.
class PickedText extends Picked {
  @override
  final int page;
  final List<Quad> quads;
  final String text;

  /// What is selected of the pages after it, when all of the file is.
  final Map<int, List<Quad>> after;
  PickedText(this.page, this.quads, this.text, {this.after = const {}});

  List<Quad> on(int page) =>
      page == this.page ? quads : after[page] ?? const [];
}

/// A comment on a page, picked to be read, answered to or changed.
class PickedComment extends Picked {
  @override
  int get page => comment.page;
  final PageComment comment;

  /// What the person has it say now. It is kept when they go on to anything
  /// else ([DocSession.keepDraft]).
  String draft;

  /// Whether the keys go to its words at once: it was just made for them.
  final bool write;
  bool _kept = false;
  PickedComment(this.comment, {this.write = false}) : draft = comment.text;

  bool get edited => !_kept && draft.trimRight() != comment.text.trimRight();
}

/// The ways an entry of the contents can go in the list.
enum EntryMove { up, down, inward, outward }

/// The colours a comment can have, as other readers have them too: red, green
/// and blue from 0 to 1. They are the file's, whatever the window looks like.
const commentColors = <(String, (double, double, double))>[
  ('Yellow', (1, 0.82, 0.28)),
  ('Green', (0.45, 0.78, 0.45)),
  ('Blue', (0.42, 0.68, 0.95)),
  ('Pink', (0.96, 0.55, 0.68)),
  ('Red', (0.85, 0.25, 0.2)),
];

/// The place at the head of the window: a page and how far down it, and
/// whether the page's own head is in view there.
typedef PlaceInView = ({int page, double y, bool top});

/// Where a caret is drawn: its page, and its foot and its head there, in
/// points.
typedef Caret = (int page, (double, double, double, double));

/// Text being typed into a paragraph, where it stands. The page follows
/// every keystroke, and so do the next ones when the paragraph goes on
/// there; all of it is one step when the typing ends. Splitting the
/// paragraph, joining it with another or giving it another shape is a step
/// of its own, and the typing goes on after it in a new [Typing].
class Typing {
  /// A line of the paragraph and the page it is on, as they were numbered
  /// when the typing began: every keystroke starts again from the pages as
  /// they were.
  final int page;
  int line;

  /// The paragraph when the typing began.
  final PagePara start;

  /// Set when the text is new on the page ([DocSession.putText]): every
  /// keystroke puts all of it there again.
  final NewText? fresh;

  final Caret _head;

  /// What is selected of the text, with the caret at [extent]: places in
  /// [want]. The keys, the pages and the controls under them all go by it;
  /// [DocSession.moveCaret] sets it.
  int base, extent;
  int get from => math.min(base, extent);
  int get to => math.max(base, extent);

  /// Whether the keys may go elsewhere for a moment (to the controls under
  /// the page) without the typing ending.
  bool held = false;

  /// Whether the paragraph is just being split, or joined with another.
  bool busy = false;

  /// Set when the keys should come back to the page
  /// ([DocSession.takeKeys]): the text field takes them, and clears this.
  bool refocus = false;

  /// Whether the page has to be set again though the text is the same (the
  /// font of new text changed).
  bool stale = false;

  /// The paragraph's text when the typing began.
  String get original => start.text;

  /// What has been typed so far, and what the page was last set to.
  String want;
  String shown;

  /// The last text there was room for: what the page keeps showing when it
  /// could not follow ([trouble]).
  String good;

  /// The paragraph as the page has it now.
  PagePara para;

  /// Whether the page differs from what it was (a step stands for it).
  bool live = false;

  /// Why the page could not follow what was typed, when it could not.
  String? trouble;

  /// What the person should know about how it was set: a font that stands
  /// in, a paragraph that grew.
  String? note;

  /// Why the last key did nothing. Gone with the next one that does.
  String? hint;

  /// Enter was pressed at the end: the next letter starts a paragraph under
  /// this one ([DocSession.breakTyping]).
  bool breaks = false;

  /// The pages that changed too, apart from those the paragraph stands on.
  Set<int> others = const {};

  Typing(this.page, this.line, this.start, this._head)
    : base = 0,
      extent = 0,
      want = start.text,
      shown = start.text,
      good = start.text,
      para = start,
      fresh = null;

  Typing.fresh(this.page, NewText this.fresh, {String words = ''})
    : line = -1,
      start = PagePara.none,
      want = words,
      base = words.length,
      extent = words.length,
      shown = '',
      good = '',
      para = PagePara.none,
      _head = (page, (0, 0, 0, 0));

  /// Whether what was typed is on the page.
  bool get settled => want == shown && !stale;

  /// Where the caret stands while the page shows nothing of the text.
  Caret get head => switch (fresh) {
    null => _head,
    final f => (page, (f.x, f.y + f.size * 1.2, f.x, f.y)),
  };

  /// Whether the paragraph can be split, joined with another and given
  /// another shape. The engine says why not ([PagePara.fixed]).
  bool get shapes => fresh == null && start.fixed == null;
}

/// A paragraph's block being given another width or height by hand. The page
/// follows the hand, with the text set to the block again; all of it is one
/// step when the hand lets go.
class Shaping {
  /// The paragraph as it was, and which of its parts was taken hold of:
  /// every move of the hand starts again from there.
  final PagePara start;
  final int part;

  /// The edges as they are wanted, in points of the part's page; null for
  /// one that was not taken hold of.
  double? left, right, bottom;

  /// The edges the page shows, and the last ones there was room for.
  (double?, double?, double?) shown = asItWas, good = asItWas;

  /// Whether the page differs from what it was (a step stands for it).
  bool live = false;

  /// Why the page could not follow the hand, when it could not.
  String? trouble;

  Shaping(this.start, this.part);

  static const (double?, double?, double?) asItWas = (null, null, null);
  (double?, double?, double?) get want => (left, right, bottom);
  bool get settled => want == shown;
}

/// Where [now] is not the same as [was]: from the first letter that differs
/// up to the end of the last one, in [now].
(int, int) _differs(String was, String now) {
  var from = 0, same = 0;
  while (from < was.length && from < now.length && was[from] == now[from]) {
    from++;
  }
  while (same < was.length - from &&
      same < now.length - from &&
      was[was.length - 1 - same] == now[now.length - 1 - same]) {
    same++;
  }
  return (from, now.length - same);
}

/// The place in [to] that place [at] of [from] is: the two are the same text,
/// but one may have lost a space where a line ends.
int samePlace(String from, int at, String to) {
  if (from == to) return math.min(at, to.length);
  var letters = 0, spaces = 0;
  for (var i = 0; i < at && i < from.length; i++) {
    if (from[i] == ' ') {
      spaces++;
    } else {
      letters++;
      spaces = 0;
    }
  }
  var i = 0;
  for (; i < to.length && letters > 0; i++) {
    if (to[i] != ' ') letters--;
  }
  for (; i < to.length && spaces > 0 && to[i] == ' '; i++) {
    spaces--;
  }
  return i;
}

/// A place the viewer is asked to bring into view.
class Jump {
  final int page;

  /// How far down the page, in points; the top when null.
  final double? y;
  const Jump(this.page, [this.y]);
}

enum SuggestionState { waiting, accepted, dismissed, withdrawn, stale }

/// A change an assistant suggests. Nothing in the document changes until
/// the person accepts it, and then it is a step they can undo.
class Suggestion {
  /// `s1`, `s2`, …: never used for another suggestion.
  final String id;

  /// The assistant's name.
  final String by;
  final int page;

  /// text, paragraph, font, add, place, remove, move, resize, picture, field,
  /// comment, link, contents or block.
  final String kind;

  /// What it would do, in a line: "Change “teh” to “the”".
  final String summary;

  /// The line as it reads now and as it would read (text), or the value a
  /// field would get.
  final String? before, after;

  /// Where on the page it is, as it was when suggested.
  final Box? where;

  /// Its lines, when it is about words that run over more than one.
  final List<Box> boxes;

  /// Why, in the assistant's words.
  final String? reason;

  /// What the engine is asked to do once accepted.
  final Json change;

  SuggestionState state = SuggestionState.waiting;

  /// Why it could not be made, when it could not.
  String? note;

  /// Which of the lines that read alike it is about, how many there were,
  /// and where that one stood.
  ({int nth, int of, Box where})? _among;

  Suggestion({
    required this.id,
    required this.by,
    required this.page,
    required this.kind,
    required this.summary,
    required this.change,
    this.before,
    this.after,
    this.where,
    this.boxes = const [],
    this.reason,
  });

  bool get waiting => state == SuggestionState.waiting;
}

/// Thrown when something cannot be done now, in words for the person.
class Refused implements Exception {
  final String message;
  const Refused(this.message);
  @override
  String toString() => message;
}

class _Bell extends ChangeNotifier {
  void ring() => notifyListeners();
}

/// One open PDF: what the window shows of it, what is picked, what was
/// searched for, the steps taken and what assistants suggest. Every change
/// goes through here to the engine, one at a time.
class DocSession extends ChangeNotifier {
  final Engine engine;
  DocInfo _info;
  History _history = const History(
    steps: [],
    position: 0,
    revision: 0,
    canUndo: false,
    canRedo: false,
    changed: false,
  );

  DocSession._(this.engine, this._info, this._store);

  final BookmarkStore _store;

  /// Opens [path]. A file that needs a password comes back [locked]; call
  /// [unlock] with what the person types.
  static Future<DocSession> open(
    Engine engine,
    String path, {
    BookmarkStore? bookmarks,
  }) async {
    final info = DocInfo.fromJson(await engine.call('open', {'path': path}));
    final session = DocSession._(
      engine,
      info,
      bookmarks ?? BookmarkStore.memory(),
    );
    if (!info.locked) await session._refreshHistory();
    return session;
  }

  bool _disposed = false;
  bool get disposed => _disposed;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _letGo();
    jump.dispose();
    look.dispose();
    place.dispose();
    busy.dispose();
    unplaced.dispose();
    _caretMoves.dispose();
    // The engine lets go of the file; nothing waits for it.
    unawaited(
      engine.call('close', {'doc': doc}).catchError((_) => <String, dynamic>{}),
    );
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  bool _runsOn = true;

  /// Whether words a page has no room for go on to one that only looks like
  /// the next page of the text. Where a paragraph is cut by the foot of a
  /// page they always do.
  bool get runsOn => _runsOn;
  Future<void> setRunsOn(bool on) => _serial(() async {
    await engine.call('runOn', {'doc': doc, 'on': on});
    _runsOn = on;
    _changed();
  });

  // -------------------------------------------------------------------
  // The file.

  DocInfo get info => _info;
  int get doc => _info.doc;
  String get path => _info.path;
  String get name => p.basename(path);

  /// The document's own title, or its file name.
  String get title => _info.title.trim().isEmpty ? name : _info.title.trim();
  bool get locked => _info.locked;
  int get pageCount => _info.pages;

  /// Gives the password of a locked file, or the owner password of one
  /// that restricts changes. Throws [EngineError] `wrong-password`.
  Future<void> unlock(String password) => _serial(() async {
    _info = DocInfo.fromJson(
      await engine.call('unlock', {'doc': doc, 'password': password}),
    );
    await _refreshHistory();
    _changed();
  });

  // -------------------------------------------------------------------
  // One engine call at a time, in the order asked.

  Future<void> _tail = Future.value();

  Future<T> _serial<T>(Future<T> Function() work) {
    final done = Completer<T>();
    _tail = _tail.then((_) async {
      if (_disposed) {
        done.completeError(const Refused('This file is closed.'));
        return;
      }
      // Work that takes a moment is seen to be under way.
      final slow = Timer(const Duration(milliseconds: 600), () {
        if (!_disposed) busy.value ??= _working;
      });
      try {
        done.complete(await work());
      } catch (e, stack) {
        done.completeError(e, stack);
      } finally {
        slow.cancel();
        if (!_disposed && busy.value == _working) busy.value = null;
      }
    });
    return done.future;
  }

  static const _working = 'Working';

  /// What is being done to the file that takes a while: "Saving".
  final busy = ValueNotifier<String?>(null);

  // The pages that changes reached and that were not let go of yet.
  final _reached = <int>{};
  bool _reachedAll = false, _reachedLeads = false;

  /// Asks the engine for a change, and remembers which pages it reached:
  /// words that find no room go on to the next page, or come back from it.
  Future<Json> _ask(String op, [Json args = const {}]) async {
    // Lines and pictures are named by their numbers, which hold for the page
    // as it was read. The engine refuses them (`stale`) if it changed since.
    final basis = _basis;
    _basis = null;
    final r = await engine.call(op, {
      'doc': doc,
      ...args,
      if (basis != null &&
          basis.page == args['page'] &&
          const {'line', 'lines', 'drawing', 'drawings'}.any(args.containsKey))
        'revision': basis.revision,
    });
    if (touchedPages(r) case final pages?) {
      _reached.addAll(pages);
    } else {
      _reachedAll = true;
    }
    if (leadsMoved(r)) _reachedLeads = true;
    return r;
  }

  // The page the change under way was asked for, as it was read then.
  ({int page, int revision})? _basis;

  /// Lets go of what was read of the pages the last changes reached, and of
  /// [also], so that they are read and drawn again. Those in [need] are read
  /// first, so that the window is never without their lines.
  Future<void> _renew({Iterable<int> need = const [], int? also}) async {
    final all = _reachedAll, pages = {..._reached, ?also};
    final leads = _reachedLeads || all;
    _reachedAll = _reachedLeads = false;
    _reached.clear();
    final read = <int, PageModel>{};
    try {
      for (final page in need.toSet()) {
        if (all || pages.contains(page) || !_models.containsKey(page)) {
          read[page] = await _readModel(page);
        }
      }
    } finally {
      all ? _touchedAll() : pages.forEach(_touched);
      if (leads) _touchedLeads();
      _models.addAll(read);
    }
  }

  // -------------------------------------------------------------------
  // Pages: what can be edited on each, its form fields and its links.

  final _models = <int, PageModel>{};
  final _modelWork = <int, Future<PageModel>>{};
  final _fields = <int, List<PdfField>>{};
  final _links = <int, List<PageLink>>{};
  final _extrasWork = <int, Future<void>>{};
  final _stamps = <int, int>{};
  int _allStamp = 0;

  /// Changes whenever [page] has to be drawn again.
  int stamp(int page) => _allStamp * 1000003 + (_stamps[page] ?? 0);

  /// The lines and pictures of [page], if they are read already.
  PageModel? modelNow(int page) => _models[page];
  List<PdfField> fieldsNow(int page) => _fields[page] ?? const [];
  List<PageLink> linksNow(int page) => _links[page] ?? const [];

  /// The lines and pictures of [page].
  Future<PageModel> model(int page) {
    final have = _models[page];
    if (have != null) return Future.value(have);
    return _modelWork[page] ??= _serial(() async {
      try {
        final m = await _readModel(page);
        _models[page] = m;
        _changed();
        return m;
      } finally {
        _modelWork.remove(page);
      }
    });
  }

  Future<PageModel> _readModel(int page) async => PageModel.fromJson(
    await engine.call('model', {'doc': doc, 'page': page, 'carets': true}),
  );

  /// The same as [model], for work that has its turn already ([_serial]).
  Future<PageModel> _have(int page) async =>
      _models[page] ??= await _readModel(page);

  /// Line [line] of [page] as it is now, if that page is read.
  PageLine? lineNow(int page, int line) {
    final lines = _models[page]?.lines ?? const [];
    return line >= 0 && line < lines.length ? lines[line] : null;
  }

  /// All of the paragraph that [line] of [page] is in, over its columns and
  /// pages, with the blocks it is set to.
  Future<PagePara> paragraph(int page, int line) =>
      _serial(() => _paragraph(page, line));

  Future<PagePara> _paragraph(int page, int line) async {
    final r = await engine.call('paragraph', {
      'doc': doc,
      'page': page,
      'line': line,
    });
    return PagePara.fromJson(r['para'] as Json);
  }

  /// The paragraph an answer to a change tells of, with its blocks: those
  /// are only told when it is asked for by itself.
  Future<PagePara> _inBlocks(Json answer) async {
    final para = PagePara.fromJson(answer);
    return para.lines.isEmpty
        ? para
        : para.inBlocksOf(await _paragraph(para.pages.first, para.lines.first));
  }

  /// Reads [page]'s form fields, links and comments, once, for the viewer.
  Future<void> extras(int page) {
    if (_fields.containsKey(page) &&
        _links.containsKey(page) &&
        _comments.containsKey(page)) {
      return Future.value();
    }
    return _extrasWork[page] ??= _serial(() async {
      try {
        final args = {'doc': doc, 'page': page};
        _fields[page] = _info.fields == 0
            ? const []
            : [
                for (final w
                    in (await engine.call('widgets', args))['widgets'] as List)
                  PdfField.fromJson(w as Json),
              ];
        _links[page] = [
          for (final l in (await engine.call('links', args))['links'] as List)
            PageLink.fromJson(l as Json),
        ];
        _comments[page] = await _commentsOf(page);
        _changed();
      } finally {
        _extrasWork.remove(page);
      }
    });
  }

  /// The text of [page] as it reads, with its blocks and lines.
  Future<Json> pageText(int page) =>
      _serial(() => engine.call('text', {'doc': doc, 'page': page}));

  List<OutlineItem>? _outline;
  Future<List<OutlineItem>>? _outlineWork;
  bool _outlineOld = false;

  /// The document's own table of contents; empty when it has none.
  List<OutlineItem>? get outlineNow => _outline;
  Future<List<OutlineItem>> outline() {
    final have = _outline;
    if (have != null && !_outlineOld) return Future.value(have);
    return _outlineWork ??= _serial(() async {
      try {
        final r = await engine.call('outline', {'doc': doc});
        final items = [
          for (final o in r['outline'] as List) OutlineItem.fromJson(o as Json),
        ];
        _outline = items;
        _outlineOld = false;
        _changed();
        return items;
      } finally {
        _outlineWork = null;
      }
    });
  }

  void _touched(int page) {
    _models.remove(page);
    _fields.remove(page);
    _links.remove(page);
    _comments.remove(page);
    _commentsOld = true;
    _stamps[page] = (_stamps[page] ?? 0) + 1;
  }

  void _touchedAll() {
    _models.clear();
    _fields.clear();
    _comments.clear();
    _commentsOld = true;
    _allStamp++;
  }

  /// What links and the contents lead to went elsewhere. The contents that
  /// are shown stay until they are read again.
  void _touchedLeads() {
    _links.clear();
    if (_outline == null) return;
    _outlineOld = true;
    unawaited(outline().then((_) {}, onError: (_) {}));
  }

  // -------------------------------------------------------------------
  // The window's place in the document.

  Tool _tool = Tool.read;
  Tool get tool => _tool;
  set tool(Tool value) {
    if (value == _tool) return;
    _tool = value;
    _leave(_picked);
    _picked = null;
    _letGo();
    unawaited(_finish().catchError((_) {}));
    _changed();
  }

  int _page = 0;

  /// The page in view.
  int get page => _page;
  set page(int value) {
    if (value == _page || value < 0 || value >= pageCount) return;
    _page = value;
    _changed();
  }

  /// The place at the head of the window: a page and how far down it. The
  /// viewer says it.
  final place = ValueNotifier<PlaceInView>((page: 0, y: 0, top: true));

  /// Where the viewer is asked to go; it listens.
  final jump = ValueNotifier<Jump?>(null);

  /// What the viewer is asked to have in view. It goes no farther than it has
  /// to for it.
  final look = ValueNotifier<({int page, Box box})?>(null);

  void goTo(int page, {double? y}) {
    if (page < 0 || page >= pageCount) return;
    if (_before.lastOrNull != place.value) _before.add(place.value);
    if (_before.length > 100) _before.removeAt(0);
    _beyond.clear();
    _goTo(page, y);
  }

  void _goTo(int page, double? y) {
    jump.value = Jump(page, y);
    this.page = page;
  }

  // Where the person was before each jump, and where they came back from.
  final _before = <PlaceInView>[], _beyond = <PlaceInView>[];

  bool get canGoBack => _before.isNotEmpty;
  bool get canGoForth => _beyond.isNotEmpty;

  /// Goes to where the person was before the last jump: from what a link led
  /// to back to the link.
  void goBack() => _return(_before, _beyond);
  void goForth() => _return(_beyond, _before);

  void _return(List<PlaceInView> from, List<PlaceInView> to) {
    if (from.isEmpty) return;
    final at = from.removeLast();
    to.add(place.value);
    if (at.page < pageCount) _goTo(at.page, at.top ? null : at.y);
  }

  Picked? _picked;
  Picked? get picked => _picked;

  /// Puts back what the mouse has hold of, as if it had not been taken; set
  /// while a drag on a page goes on.
  void Function()? stopDrag;

  void pick(Picked? value) {
    if (!identical(value, _picked)) _leave(_picked);
    _picked = value;
    _letGo();
    if (value != null) unawaited(_finish().catchError((_) {}));
    _changed();
    if (value is PickedBlock) unawaited(_askAbout(value));
  }

  /// Asks how the paragraph that was picked stands over its columns and
  /// pages, and whether it can be given another shape.
  Future<void> _askAbout(PickedBlock picked) async {
    if (picked.para != null) return;
    try {
      final para = await paragraph(picked.page, picked.at.line);
      if (!identical(_picked, picked)) return;
      _picked = PickedBlock(
        picked.page,
        picked.lines,
        picked.at,
        narrowed: picked.narrowed,
        para: para,
      );
      _changed();
    } catch (_) {
      // It can still be moved and removed.
    }
  }

  Placing? _placing;

  /// Nothing waits to be placed any more; a file written only for it goes.
  void _letGo() {
    final was = _placing;
    _placing = null;
    if (was is PlacingPicture && was.temporary) {
      // Only the folder that was made for it.
      final folder = File(was.file).parent;
      if (p.basename(folder.path).startsWith('palimpsest-sign-')) {
        unawaited(folder.delete(recursive: true).then((_) {}, onError: (_) {}));
      }
    }
  }

  /// What waits to be put on a page by the next click there.
  Placing? get placing => _placing;
  set placing(Placing? value) {
    if (!identical(value, _placing)) _letGo();
    _placing = value;
    if (value != null) {
      _leave(_picked);
      _picked = null;
      unawaited(_finish().catchError((_) {}));
    }
    _changed();
  }

  /// Ends what follows the hand: a block being sized, text being typed. What
  /// was done so far is kept.
  Future<void> _finish() async {
    await keepDraft();
    if (_shaping != null) await endShaping();
    if (_typing != null) {
      final t = await endTyping();
      // Nobody pressed "Done": the window still has to say what is missing.
      if (t?.trouble != null && !_disposed) unplaced.value = t;
    }
  }

  /// A typing that another change ended (a save, another tool, a step) while
  /// the page had no room for all of it. The window tells the person, and
  /// sets this back to null.
  final unplaced = ValueNotifier<Typing?>(null);

  // -------------------------------------------------------------------
  // Typing into a paragraph.

  Typing? _typing;

  /// The paragraph being typed in, if one is.
  Typing? get typing => _typing;

  final _caretMoves = _Bell();

  /// Tells when the caret, or what is selected of the text being typed, has
  /// moved ([moveCaret]). Every page that shows some of the paragraph draws
  /// it.
  Listenable get caretMoves => _caretMoves;

  /// Puts the caret before place [extent] of the text being typed, and
  /// selects what is between it and [base].
  void moveCaret(int base, int extent) {
    final t = _typing;
    if (t == null || _disposed) return;
    base = base.clamp(0, t.want.length);
    extent = extent.clamp(0, t.want.length);
    if (t.base == base && t.extent == extent) return;
    t
      ..base = base
      ..extent = extent;
    _caretMoves.ring();
  }

  /// Where the caret stands. Null when nothing is typed in, or while its page
  /// is not read.
  Caret? get caret {
    final t = _typing;
    if (t == null) return null;
    if (t.para.lines.isEmpty) return t.head;
    final (slot, index) = t.para.placeOf(t.extent);
    final page = t.para.pages[slot];
    final line = lineNow(page, t.para.lines[slot]);
    if (t.breaks && line != null) {
      // Under the last line, where the paragraph to come would start.
      final box = line.quad.bounds;
      final part = t.para.partAt(slot);
      final left = part < 0 ? box.left : t.para.parts[part].box.left;
      final under = box.bottom + line.size * 0.2;
      return (page, (left, under + line.size, left, under));
    }
    return line == null ? null : (page, line.caret(index));
  }

  /// What the letters picked of the typed text are set in, or all of them
  /// where none are: null for what is not the same throughout.
  ({String? font, double? size, bool? bold, bool? italic}) get typedStyle {
    final t = _typing;
    if (t == null) return (font: null, size: null, bold: null, italic: null);
    if (t.fresh case final f?) {
      return (font: f.font, size: f.size, bold: f.bold, italic: f.italic);
    }
    final all = t.from == t.to;
    final from = all ? 0 : t.from, to = all ? t.want.length : t.to;
    // Spaces may be of another size, which nobody sees: the letters say it.
    final found = <LineFont>[], spaces = <LineFont>[];
    for (var slot = 0; slot < t.para.lines.length; slot++) {
      final line = lineNow(t.para.pages[slot], t.para.lines[slot]);
      if (line == null) continue;
      final start = t.para.at[slot], end = start + t.para.len[slot];
      if (end <= from || start >= to) continue;
      for (final (i, f) in line.fonts.indexed) {
        final a = start + f.from;
        final b = i + 1 < line.fonts.length
            ? start + line.fonts[i + 1].from
            : end;
        if (a >= to || b <= from) continue;
        final letters = t.para.text.substring(
          a,
          math.min(b, t.para.text.length),
        );
        (letters.trim().isEmpty ? spaces : found).add(f);
      }
    }
    T? same<T>(T Function(LineFont f) of) {
      final values = {for (final f in found.isEmpty ? spaces : found) of(f)};
      return values.length == 1 ? values.single : null;
    }

    return (
      font: same((f) => f.font),
      size: same((f) => f.size),
      bold: same((f) => f.bold),
      italic: same((f) => f.italic),
    );
  }

  /// Enter at the end of the paragraph: the next letter starts another one
  /// under it. Nothing is on the page before that.
  void breakTyping(bool on) {
    final t = _typing;
    if (t == null || t.breaks == on) return;
    t
      ..breaks = on
      ..hint = null;
    _changed();
    _caretMoves.ring();
  }

  /// Says why a key did nothing.
  void hintTyping(String words) {
    _typing?.hint = words;
    _changed();
  }

  /// The line that comes after ([down]) or before the paragraph being typed
  /// in: the nearest one in its column, or that of the next page.
  Future<(int, PageLine)?> lineBeyond({required bool down}) async {
    final t = _typing;
    if (t == null || t.para.lines.isEmpty) return null;
    final slot = down ? t.para.lines.length - 1 : 0;
    var page = t.para.pages[slot];
    final own = lineNow(page, t.para.lines[slot]);
    if (own == null) return null;
    final box = own.quad.bounds;
    bool beside(Box o) => o.right > box.left + 1 && o.left < box.right - 1;
    PageLine? best;
    for (final l in (await model(page)).lines) {
      final o = l.quad.bounds;
      if (!l.editable || !beside(o)) continue;
      final off = down ? o.top - box.top : box.top - o.top;
      if (off < 1) continue;
      final had = best?.quad.bounds.top;
      if (had == null || (down ? o.top < had : o.top > had)) best = l;
    }
    if (best != null) return (page, best);
    page += down ? 1 : -1;
    if (page < 0 || page >= pageCount) return null;
    final lines = (await model(page)).lines.where((l) => l.editable);
    if (lines.isEmpty) return null;
    return (
      page,
      lines.reduce((a, b) {
        final under = a.quad.bounds.top > b.quad.bounds.top;
        return under == down ? b : a;
      }),
    );
  }

  // -------------------------------------------------------------------
  // Links the person puts on the pages.

  static bool _over(Box a, Box b) =>
      math.min(a.right, b.right) - math.max(a.left, b.left) > 0.5 &&
      math.min(a.bottom, b.bottom) - math.max(a.top, b.top) >
          0.4 * math.min(a.height, b.height);

  /// Where the letters picked of the typed text stand; empty when none are.
  List<LinkPlace> get typedPlaces {
    final t = _typing;
    if (t == null || t.from == t.to) return const [];
    final found = <int, List<Box>>{};
    for (var slot = 0; slot < t.para.lines.length; slot++) {
      final page = t.para.pages[slot];
      final line = lineNow(page, t.para.lines[slot]);
      final start = t.para.at[slot];
      final from = math.max(t.from, start) - start;
      final to = math.min(t.to, start + t.para.len[slot]) - start;
      if (line == null || from >= to) continue;
      final (ax, ay, bx, by) = line.caret(from);
      final (cx, cy, dx, dy) = line.caret(to);
      final xs = [ax, bx, cx, dx], ys = [ay, by, cy, dy];
      (found[page] ??= []).add(
        Box(
          xs.reduce(math.min),
          ys.reduce(math.min),
          xs.reduce(math.max),
          ys.reduce(math.max),
        ),
      );
    }
    return [for (final e in found.entries) (page: e.key, boxes: e.value)];
  }

  /// Where [picked] stands, as something to link.
  static List<LinkPlace> placesOf(Picked picked) {
    final boxes = switch (picked) {
      PickedLine(:final line) => [line.quad.bounds],
      PickedBlock(:final lines) => [for (final l in lines) l.quad.bounds],
      PickedDrawing(:final drawing) => [drawing.quad.bounds],
      _ => const <Box>[],
    };
    return boxes.isEmpty ? const [] : [(page: picked.page, boxes: boxes)];
  }

  /// The link that lies over the first of [places], if one does.
  (int, PageLink)? linkOver(List<LinkPlace> places) {
    for (final place in places) {
      for (final link in linksNow(place.page)) {
        if (link.link >= 0 &&
            link.boxes.any((b) => place.boxes.any((o) => _over(b, o)))) {
          return (place.page, link);
        }
      }
    }
    return null;
  }

  /// The link the caret is in, or that what is selected touches.
  (int, PageLink)? get typedLink {
    final t = _typing;
    if (t == null) return null;
    if (t.from != t.to) return linkOver(typedPlaces);
    if (t.breaks || caret == null) return null;
    final (page, (x0, y0, x1, y1)) = caret!;
    for (final link in linksNow(page)) {
      if (link.link >= 0 && link.contains((x0 + x1) / 2, (y0 + y1) / 2)) {
        return (page, link);
      }
    }
    return null;
  }

  static Json _aimed(LinkAim to) => {
    if (to.uri case final uri?)
      'uri': uri
    else
      'to': {'page': to.page, 'y': to.y ?? 0},
  };

  /// Links what stands at [places]. The links that lie there already give way
  /// to it.
  Future<void> putLink(List<LinkPlace> places, LinkAim to, {String by = you}) {
    final gone = <Json>[
      for (final place in places)
        for (final link in linksNow(place.page))
          if (link.link >= 0 &&
              link.boxes.every((b) => place.boxes.any((o) => _over(b, o))))
            {'page': place.page, 'link': link.link},
    ];
    return _linkStep('Added a link', places.first.page, {
      'parts': [
        for (final place in places)
          {
            'page': place.page,
            'boxes': [
              for (final b in place.boxes) [b.left, b.top, b.right, b.bottom],
            ],
            'revision': ?_models[place.page]?.revision,
          },
      ],
      'drop': gone,
      ..._aimed(to),
    }, by: by);
  }

  /// Lets [link] of [page] lead elsewhere.
  Future<void> changeLink(int page, PageLink link, LinkAim to) =>
      _linkStep('Changed a link', page, {
        'change': [
          {'page': page, 'link': link.link},
        ],
        ..._aimed(to),
      });

  /// Takes [link] off [page]. Its words stay.
  Future<void> removeLink(int page, PageLink link, {String by = you}) =>
      _linkStep('Removed a link', page, {
        'drop': [
          {'page': page, 'link': link.link},
        ],
      }, by: by);

  Future<void> _linkStep(
    String what,
    int page,
    Json args, {
    String by = you,
  }) async {
    _mayType();
    final typing = _typing;
    if (by != you || typing == null || typing.fresh != null) {
      await _step(
        StepNote(what, by: by, page: page),
        () => _ask('editLinks', args),
      );
      await extras(page);
      return;
    }
    await _besideTyping(what, page, () => _ask('editLinks', args));
  }

  /// A step that puts something over the words being typed, which stay as they
  /// are: the typing goes on, from the pages with it on them.
  Future<void> _besideTyping(
    String what,
    int page,
    Future<void> Function() change,
  ) async {
    final base = _typing!.base, extent = _typing!.extent;
    await _onTyped((t, text) async {
      await change();
      final para = await _paragraph(t.para.pages.first, t.para.lines.first);
      await _renew(need: para.pages);
      await _refreshHistory();
      final at = _placeOn(para, extent);
      _noteStep(StepNote(what, page: page, before: at, after: at));
      _goOn(
        t,
        para,
        t.want == text ? para.text : t.want,
        base: base,
        extent: extent,
      );
    });
    await extras(page);
  }

  /// Gives the keys back to the text that is typed, after they were
  /// elsewhere for a moment ([Typing.held]).
  void takeKeys() {
    _typing?.refocus = true;
    _changed();
  }

  /// Starts typing in the paragraph [line] of [page] is in, all of it, over
  /// its columns and pages. What was being typed elsewhere is kept first.
  Future<Typing?> startTyping(int page, PageLine line) async {
    await _finish();
    _mayType();
    return _serial(() async {
      final para = await _paragraph(page, line.line);
      await _renew(need: para.pages);
      final t = Typing(page, line.line, para, _headOf(para));
      _picked = null;
      _typing = t;
      _changed();
      return t;
    });
  }

  /// Where a caret before the first letter of [para] stands.
  Caret _headOf(PagePara para) {
    final page = para.pages.first;
    return (page, lineNow(page, para.lines.first)?.caret(0) ?? (0, 0, 0, 0));
  }

  /// Place [at] of the text of [para], as its pages are numbered now.
  static TextPlace? _placeOn(PagePara para, int at) => para.lines.isEmpty
      ? null
      : (page: para.pages.first, line: para.lines.first, at: at);

  /// Starts new text on [page] with its top left corner at ([x], [y]); with
  /// a [width] its words are set to it. Nothing is on the page until
  /// something is typed, or it has [words] to begin with.
  Future<Typing?> putText(
    int page,
    double x,
    double y, {
    double? width,
    String words = '',
  }) async {
    await _finish();
    _mayType();
    final m = await model(page);
    if (_disposed) return null;
    // As large as most of the page's own text.
    final sizes = <double, int>{};
    for (final l in m.lines) {
      if (l.size > 0) sizes[l.size] = (sizes[l.size] ?? 0) + l.text.length;
    }
    var size = 11.0, most = 0;
    for (final MapEntry(:key, :value) in sizes.entries) {
      if (value > most) (size, most) = (key, value);
    }
    _letGo();
    _picked = null;
    _tool = Tool.edit;
    final typing = _typing = Typing.fresh(
      page,
      NewText(x, y, width: width, size: size),
      words: words,
    );
    _changed();
    if (words.isNotEmpty) unawaited(_follow().catchError((_) {}));
    return typing;
  }

  /// The paragraph now reads [text]: the page follows, a moment later.
  void type(String text) {
    final t = _typing;
    if (t == null || t.want == text) return;
    t
      ..want = text
      ..hint = null;
    unawaited(_follow().catchError((_) {}));
  }

  bool _following = false;

  /// Brings the pages up to what was typed, or to how the hand holds a
  /// block. Keystrokes and moves that arrive while the engine works are
  /// taken together.
  Future<void> _follow() async {
    if (_following) return;
    _following = true;
    try {
      await _serial(() async {
        while (!_disposed) {
          final typing = _typing, shaping = _shaping;
          if (shaping != null) {
            // What is typed meanwhile waits for the hand to let go.
            if (shaping.settled) break;
            await _reshape(shaping);
          } else if (typing != null && !typing.settled) {
            await _retype(typing);
          } else {
            break;
          }
          _changed();
        }
      });
    } finally {
      _following = false;
    }
  }

  /// Sets the paragraph to what was typed, from the pages as they were when
  /// the typing began: the step taken for the keystrokes before goes first.
  /// Where there is no room for it, the page keeps the last there was.
  Future<void> _retype(Typing t) async {
    final want = t.want;
    var para = t.start;
    var others = <int>{};
    final notes = <String>[];
    Future<void> put(String text) async {
      if (t.fresh case final fresh?) {
        if (text.trim().isEmpty) return;
        final r = await _ask('insertText', {
          'page': t.page,
          'x': fresh.x,
          'y': fresh.y,
          'text': text,
          'size': fresh.size,
          'width': ?fresh.width,
          'font': ?fresh.font,
          if (fresh.bold) 'bold': true,
          if (fresh.italic) 'italic': true,
        });
        t
          ..live = r['changed'] == true
          ..line = r['line'] as int? ?? -1;
        return;
      }
      if (text == t.original) return;
      final r = await _ask('type', {
        'page': t.page,
        'line': t.line,
        'text': text,
      });
      t.live = r['changed'] == true;
      others = {...?touchedPages(r)};
      // Not told, the numbers its lines had are no longer to go by.
      para = switch (r['para']) {
        final Json p => await _inBlocks(p),
        _ => PagePara.none,
      };
      if (r['font'] case final Json font) {
        final name = font['name'] as String? ?? 'another font';
        notes.add(
          font['same'] == false
              ? 'Some of it is set in $name: this file\'s own font has no such letters, and no font of the same design is on this computer.'
              : 'The letters this file\'s font lacked come from $name on this computer.',
        );
      }
      if (r['note'] case final String note) notes.add(note);
      if (r['touches'] == true) notes.add(_touches);
    }

    t
      ..stale = false
      ..trouble = null;
    try {
      if (t.live) {
        await _ask('undo');
        t.live = false;
      }
      try {
        await put(want);
        t.good = want;
      } on EngineError catch (e) {
        t.trouble = e.message;
        try {
          if (t.good != want) await put(t.good);
        } on EngineError {
          // Not in this font either: the page is as it was.
          t.good = t.original;
        }
      }
    } finally {
      await _renew(need: {t.page, ...para.pages}, also: t.page);
      await _refreshHistory();
      if (t.fresh != null && t.live) {
        para = _paraOn(_models[t.page]!, t.line) ?? para;
      }
      if (t.live) {
        // One step for all of it, whatever was typed before.
        final (from, to) = _differs(t.original, t.good);
        _noteStep(
          t.fresh != null
              ? StepNote('Added text', page: t.page)
              : StepNote(
                  'Changed text',
                  page: t.page,
                  before: (page: t.page, line: t.line, at: from),
                  after: _placeOn(para, to),
                ),
        );
      }
      t
        ..para = para
        ..others = others.difference({t.page, ...para.pages})
        ..note = notes.isEmpty ? null : notes.join(' ')
        ..shown = want;
    }
  }

  static const _touches = 'It now reaches over something else on the page.';

  /// The paragraph line [line] of page [m] is in, as that page by itself has
  /// it.
  static PagePara? _paraOn(PageModel m, int line) {
    if (line < 0 || line >= m.lines.length) return null;
    final own = m.lines[line], para = m.paraOf(own);
    return PagePara(
      lines: para?.lines ?? [line],
      pages: List.filled(para?.lines.length ?? 1, m.page),
      text: para?.text ?? own.text,
      at: para?.at ?? const [0],
      len: para?.len ?? [own.text.length],
      wraps: para?.wraps ?? false,
    );
  }

  /// Ends the typing. With [keep] false the paragraph goes back to what it
  /// was when the typing in it began. Answers what was typed, to tell the
  /// person about it; null when it had ended already.
  Future<Typing?> endTyping({bool keep = true}) async {
    var t = _typing;
    if (t == null) return null;
    if (_shaping != null) await endShaping();
    var ended = false;
    try {
      while (_typing != null) {
        // A paragraph that was split or joined meanwhile is typed in anew:
        // then that is what ends.
        t = _typing!;
        if (!keep) t.want = t.original;
        await _follow();
        // A follow that was already running has to finish too.
        await _serial(() async {});
        if (identical(_typing, t) && t.settled) break;
      }
    } finally {
      ended = identical(_typing, t);
      if (ended) _typing = null;
      if (_query.isNotEmpty) unawaited(search(_query, go: false));
      _changed();
    }
    return ended ? t : null;
  }

  /// The typing goes on in [para], from a step that was just taken on it. It
  /// now reads [want], with what was typed while the engine was at it.
  void _goOn(
    Typing t,
    PagePara para,
    String want, {
    required int base,
    required int extent,
    String? note,
  }) {
    final next = Typing(para.pages.first, para.lines.first, para, _headOf(para))
      ..want = want
      ..base = base.clamp(0, want.length)
      ..extent = extent.clamp(0, want.length)
      ..held = t.held
      ..refocus = t.refocus
      ..note = note;
    _typing = next;
    if (!next.settled) unawaited(_follow().catchError((_) {}));
  }

  /// Runs [change] on the paragraph being typed in, once its page shows what
  /// was typed ([text]). What is typed while it runs is not lost.
  Future<void> _onTyped(
    Future<void> Function(Typing t, String text) change,
  ) async {
    final t = _typing;
    if (t == null || t.busy || t.fresh != null || _shaping != null) return;
    t.busy = true;
    try {
      await _serial(() async {
        if (!identical(t, _typing)) return;
        _mayChange();
        try {
          while (!t.settled) {
            await _retype(t);
          }
          if (t.trouble case final why?) throw Refused(why);
          if (t.para.lines.isNotEmpty) await change(t, t.want);
        } catch (_) {
          // It may have failed after the engine had changed the page.
          await _renew();
          await _refreshHistory();
          rethrow;
        } finally {
          _changed();
        }
      });
    } finally {
      t.busy = false;
    }
  }

  /// Makes two of the paragraph being typed in: the second starts with what
  /// stands at place [at] of its text, and the typing goes on in it. What
  /// was typed before is a step of its own.
  Future<void> splitTyping(int at) {
    final first = _typing?.want.substring(0, at) ?? '';
    return _onTyped((t, text) async {
      // Taken out again meanwhile: then there is nothing to split.
      if (!text.startsWith(first)) return;
      final page = t.para.pages.first, line = t.para.lines.first;
      final read = await _paragraph(page, line);
      final place = samePlace(text, at, read.text);
      final r = ParaChange.fromJson(
        await _ask('split', {'page': page, 'line': line, 'at': place}),
      );
      await _renew(need: r.para.pages);
      await _refreshHistory();
      _noteStep(
        StepNote(
          'Split a paragraph',
          page: r.para.pages.first,
          before: (page: page, line: line, at: place),
          after: _placeOn(r.para, 0),
        ),
      );
      final typed = t.want;
      _goOn(
        t,
        r.para,
        typed == text || !typed.startsWith(first)
            ? r.para.text
            : typed.substring(at),
        base: t.base - at,
        extent: t.extent - at,
        note: _said(r),
      );
    });
  }

  /// Makes one of the paragraph being typed in and the one after it ([next])
  /// or before it. The typing goes on in both, with the caret where it was.
  Future<void> joinTyping({required bool next}) => _onTyped((t, text) async {
    final page = t.para.pages.first, line = t.para.lines.first;
    final r = ParaChange.fromJson(
      await _ask('join', {
        'page': page,
        'line': line,
        'with': next ? 'next' : 'previous',
      }),
    );
    await _renew(need: r.para.pages);
    await _refreshHistory();
    final all = r.para.text, typed = t.want, note = _said(r);
    // Up to the last letter of the first.
    final end = all.substring(0, r.at).trimRight().length;
    _noteStep(
      StepNote(
        'Joined two paragraphs',
        page: page,
        before: (page: page, line: line, at: next ? text.length : 0),
        after: _placeOn(r.para, next ? end : r.at),
      ),
    );
    if (next) {
      // With what was typed after it meanwhile.
      final want = typed == text ? all : typed + all.substring(end);
      final most = typed == text ? end : typed.length;
      _goOn(
        t,
        r.para,
        want,
        base: math.min(t.base, most),
        extent: math.min(t.extent, most),
        note: note,
      );
    } else {
      _goOn(
        t,
        r.para,
        typed == text ? all : all.substring(0, r.at) + typed,
        base: t.base + r.at,
        extent: t.extent + r.at,
        note: note,
      );
    }
  });

  /// What the person should know about a change to a paragraph.
  static String? _said(ParaChange r) {
    final all = [?r.note, if (r.touches) _touches];
    return all.isEmpty ? null : all.join(' ');
  }

  static List<String>? _families;

  /// The font families of this computer, once they have been read.
  static List<String> get familiesNow => _families ?? const [];

  /// The font families of this computer that text can be set in.
  Future<List<String>> fontFamilies() async {
    final have = _families;
    if (have != null) return have;
    final r = await engine.call('fontList', const {});
    return _families = [
      for (final f in r['families'] as List? ?? const [])
        (f as Json)['family'] as String,
    ];
  }

  /// Sets what is selected of the paragraph being typed in (all of it when
  /// nothing is) in another font: a [font] family of this computer, a
  /// [size] in points, [bold] or [italic]. The typing goes on after it.
  Future<void> restyle({
    String? font,
    double? size,
    bool? bold,
    bool? italic,
  }) async {
    final t = _typing;
    if (t == null) return;
    if (t.fresh case final fresh?) {
      if (font != null) fresh.font = font;
      if (size != null) fresh.size = size;
      if (bold != null) fresh.bold = bold;
      if (italic != null) fresh.italic = italic;
      t.stale = true;
      await _follow();
      if (t.trouble case final trouble?) throw Refused(trouble);
      return;
    }
    await _onTyped((t, text) async {
      final page = t.para.pages.first, line = t.para.lines.first;
      final read = await _paragraph(page, line);
      final from = samePlace(text, t.from, read.text);
      final to = samePlace(text, t.to, read.text);
      final steps = _history.position;
      final r = await _ask('style', {
        'page': page,
        'line': line,
        if (to > from) ...{'from': from, 'to': to},
        'font': ?font,
        'size': ?size,
        'bold': ?bold,
        'italic': ?italic,
      });
      final para = switch (r['para']) {
        final Json p => await _inBlocks(p),
        _ => PagePara.none,
      };
      await _renew(need: para.pages, also: page);
      await _refreshHistory();
      if (_history.position > steps) {
        _noteStep(
          StepNote(
            'Changed the font',
            page: page,
            before: (page: page, line: line, at: to),
            after: _placeOn(para, to),
          ),
        );
      }
      if (para.lines.isEmpty) {
        // It is not told where it stands now, so the typing ends here.
        _typing = null;
        return;
      }
      // The typing goes on where it was, with the same text selected.
      _goOn(
        t,
        para,
        t.want == text ? para.text : t.want,
        base: t.base,
        extent: t.extent,
        note: r['touches'] == true ? _touches : null,
      );
    });
  }

  // -------------------------------------------------------------------
  // The shape of a paragraph: how wide and how high its block is, and where
  // one ends and the next begins.

  Shaping? _shaping;

  /// The block being sized, while a hand holds it.
  Shaping? get shaping => _shaping;

  /// Takes hold of part number [part] of [para], the paragraph that is
  /// picked or typed in, to give it another width or height. False when it
  /// cannot be now.
  bool startShaping(PagePara para, int part) {
    if (locked || _shaping != null || part < 0 || part >= para.parts.length) {
      return false;
    }
    // Not before the page shows what was typed, nor while it is being split.
    if (_typing case final t? when !t.settled || t.busy) return false;
    _shaping = Shaping(para, part);
    return true;
  }

  /// The edges the hand wants, in points of the part's page; null for one it
  /// does not hold. The page follows, a moment later.
  void shapeTo({double? left, double? right, double? bottom}) {
    final s = _shaping;
    if (s == null) return;
    s
      ..left = left
      ..right = right
      ..bottom = bottom;
    if (!s.settled) unawaited(_follow().catchError((_) {}));
  }

  /// Sets the block to the edges that are wanted now, from the pages as they
  /// were when the hand took hold of it.
  Future<void> _reshape(Shaping s) async {
    final want = s.want;
    final at = s.start.parts[s.part];
    ParaChange? made;
    Future<void> set((double?, double?, double?) edges) async {
      final (left, right, bottom) = edges;
      final r = ParaChange.fromJson(
        await _ask('shape', {
          'page': at.page,
          'line': s.start.lines[at.from],
          'left': ?left,
          'right': ?right,
          'bottom': ?bottom,
        }),
      );
      made = r;
      s
        ..live = r.changed
        ..good = edges;
    }

    s.trouble = null;
    try {
      if (s.live) {
        await _ask('undo');
        s.live = false;
      }
      if (want == Shaping.asItWas) {
        s.good = want;
      } else {
        await set(want);
      }
    } on EngineError catch (e) {
      // There is no room for it like that: it stays as it last was.
      s.trouble = e.message;
      if (s.good != Shaping.asItWas) await set(s.good);
    } finally {
      final para = made?.para ?? s.start;
      await _renew(need: para.pages, also: at.page);
      await _refreshHistory();
      final note = switch (made) {
        null => null,
        final r => _said(r),
      };
      final t = _typing;
      if (s.live) {
        _noteStep(
          StepNote(
            'Resized a paragraph',
            page: at.page,
            before: t == null ? null : _placeOn(s.start, t.extent),
            after: t == null
                ? null
                : _placeOn(para, samePlace(t.want, t.extent, para.text)),
          ),
        );
      }
      if (t != null) {
        t
          ..para = para
          ..note = note;
      } else {
        _picked = await _pickPart(para, s.part, note: note);
      }
      s.shown = want;
    }
  }

  /// The hand lets go of the block. With [keep] false the paragraph goes
  /// back to the shape it had. Answers what was done, to tell the person
  /// about it.
  Future<Shaping?> endShaping({bool keep = true}) async {
    final s = _shaping;
    if (s == null) return null;
    if (!keep) {
      s
        ..left = null
        ..right = null
        ..bottom = null;
    }
    try {
      while (identical(_shaping, s)) {
        await _follow();
        await _serial(() async {});
        if (s.settled) break;
      }
    } finally {
      if (identical(_shaping, s)) {
        _shaping = null;
        final t = _typing;
        if (t != null && s.live) {
          // The typing goes on from the paragraph as it stands now, with
          // what was typed while the hand held it.
          // Words the page had no room for are still wanted: another
          // shape may be just what makes room for them.
          final want = t.want == t.shown && t.trouble == null
              ? t.para.text
              : t.want;
          _goOn(
            t,
            t.para,
            want,
            base: samePlace(t.want, t.base, want),
            extent: samePlace(t.want, t.extent, want),
            note: t.note,
          );
        } else if (t != null && !t.settled) {
          unawaited(_follow().catchError((_) {}));
        }
      }
      _changed();
    }
    return s;
  }

  /// Part number [part] of [para], to be picked; the last one when there are
  /// not so many any more. For work that has its turn already.
  Future<PickedBlock?> _pickPart(
    PagePara para,
    int part, {
    String? note,
  }) async {
    if (part < 0 || para.parts.isEmpty) return null;
    part = math.min(part, para.parts.length - 1);
    final m = await _have(para.parts[part].page);
    final (from, to) = para.linesOf(part);
    final lines = [
      for (final i in para.lines.sublist(from, to))
        if (i < m.lines.length) m.lines[i],
    ];
    return lines.isEmpty
        ? null
        : PickedBlock(m.page, lines, lines.first, para: para, note: note);
  }

  /// Makes two of the paragraph that the picked line is in: the second
  /// starts with that line, and is what is picked then.
  Future<void> splitPicked() async {
    final picked = _picked;
    if (picked is! PickedBlock || picked.slot < 1) return;
    await _step(
      StepNote('Split a paragraph', page: picked.page),
      () async => ParaChange.fromJson(
        await _ask('split', {
          'page': picked.page,
          'line': picked.at.line,
          'at': picked.para!.at[picked.slot],
        }),
      ),
      repick: (r, _) => _pickPart(r.para, 0, note: _said(r)),
    );
  }

  /// Makes one of the picked paragraph and the one after it ([next]) or
  /// before it, and picks it.
  Future<void> joinPicked({required bool next}) async {
    final picked = _picked;
    if (picked is! PickedBlock) return;
    await _step(
      StepNote('Joined two paragraphs', page: picked.page),
      () async => ParaChange.fromJson(
        await _ask('join', {
          'page': picked.page,
          'line': picked.at.line,
          'with': next ? 'next' : 'previous',
        }),
      ),
      // The part of it that was in hand: where the two meet.
      repick: (r, _) {
        final joint = next ? math.max(0, r.at - 1) : r.at;
        final (slot, _) = r.para.placeOf(joint);
        return _pickPart(r.para, r.para.partAt(slot), note: _said(r));
      },
    );
  }

  /// Lets the text of the block that waits for it ([PlacingBlock]) run on in
  /// another one: that of [line] on [page], or a new one with its corner at
  /// ([x], [y]), which takes the last lines along. Picks the other one.
  Future<void> runOnIn(
    PlacingBlock placing,
    int page, {
    PageLine? line,
    double x = 0,
    double y = 0,
    double? width,
    double? height,
  }) async {
    final from = placing.from;
    this.placing = null;
    await _step(
      StepNote('Let a text run on in another block', page: from.page),
      () async => ParaChange.fromJson(
        await _ask('chain', {
          'page': from.page,
          'line': from.at.line,
          'to': {
            'page': page,
            'revision': ?_models[page]?.revision,
            if (line != null)
              'line': line.line
            else ...{
              'x': x,
              'y': y,
              'width': ?width,
              'height': ?height,
            },
          },
        }),
      ),
      repick: (r, _) => _pickPart(
        r.para,
        // The one it runs on in now is the last that starts by itself.
        line == null
            ? r.para.parts.length - 1
            : math.max(0, r.para.blockAfter(from.part)),
        note: _said(r),
      ),
    );
  }

  /// Makes two texts again of the picked block and the one that its text
  /// runs on in ([next]), or the one it comes from. No word moves.
  Future<void> partPicked({required bool next}) async {
    final picked = _picked;
    if (picked is! PickedBlock) return;
    await _step(
      StepNote('Parted two linked blocks', page: picked.page),
      () async => ParaChange.fromJson(
        await _ask('unchain', {
          'page': picked.page,
          'line': picked.at.line,
          'from': next ? 'next' : 'previous',
        }),
      ),
      repick: (r, _) =>
          _pickPart(r.para, next ? r.para.parts.length - 1 : 0, note: _said(r)),
    );
  }

  /// Picks the block the text of the picked one runs on in, or comes from,
  /// and goes to it.
  Future<void> pickLinked({required bool next}) async {
    final picked = _picked;
    if (picked is! PickedBlock || picked.para == null) return;
    final para = picked.para!;
    final part = next
        ? para.blockAfter(picked.part)
        : para.blockBefore(picked.part);
    final block = await _serial(() => _pickPart(para, part));
    if (block == null || _disposed) return;
    pick(block);
    goTo(block.page, y: block.box.top);
  }

  /// Selects the text between two points of [page] (in points), by
  /// characters, words or lines.
  Future<void> selectText(
    int page,
    (double, double) a,
    (double, double) b, {
    String unit = 'chars',
  }) async {
    final r = await _serial(
      () => engine.call('select', {
        'doc': doc,
        'page': page,
        'a': [a.$1, a.$2],
        'b': [b.$1, b.$2],
        'unit': unit,
      }),
    );
    final quads = [for (final q in r['quads'] as List) Quad.fromJson(q)];
    _picked = quads.isEmpty
        ? null
        : PickedText(page, quads, r['text'] as String? ?? '');
    _changed();
  }

  /// Selects all the text of the file, page after page. False where there is
  /// none. Something else that is picked meanwhile ends it.
  Future<bool> selectAll() async {
    final all = <int, List<Quad>>{}, words = <String>[];
    final was = _picked;
    for (var page = 0; page < pageCount; page++) {
      final r = await _serial(() {
        final (width, height) = info.sizes[page];
        return engine.call('select', {
          'doc': doc,
          'page': page,
          'a': [-1, -1],
          'b': [width + 1, height + 1],
          'unit': 'chars',
        });
      });
      if (_disposed || _tool != Tool.read || !identical(_picked, was)) {
        return true;
      }
      final quads = [for (final q in r['quads'] as List) Quad.fromJson(q)];
      if (quads.isEmpty) continue;
      all[page] = quads;
      words.add(r['text'] as String? ?? '');
    }
    if (all.isEmpty) return false;
    final first = all.keys.first;
    pick(PickedText(first, all.remove(first)!, words.join('\n'), after: all));
    return true;
  }

  /// Picks every block and picture of the page in view.
  Future<void> pickAll() async {
    final m = await model(_page);
    if (_disposed) return;
    pick(
      PickedSeveral.of(m.page, m.lines, [
        for (final d in m.drawings)
          if (d.isImage) d,
      ], m),
    );
  }

  /// The words of what is picked, to be copied: each block's as its paragraph
  /// reads, without the breaks between its lines. Empty for a picture.
  Future<String> wordsOf(Picked picked) async {
    if (picked is PickedText) return picked.text;
    final lines = switch (picked) {
      PickedLine(:final line) => [line],
      PickedBlock(:final lines) || PickedSeveral(:final lines) => lines,
      _ => const <PageLine>[],
    };
    if (lines.isEmpty) return '';
    final m = await model(picked.page);
    final said = <String>[], done = <int>{};
    for (final line in lines) {
      if (!done.add(line.line)) continue;
      final para = m.paraOf(line);
      final slot = para?.lines.indexOf(line.line) ?? -1;
      if (para == null || slot < 0) {
        said.add(line.text);
        continue;
      }
      // As many of the lines after it as are picked too.
      var last = slot;
      while (last + 1 < para.lines.length &&
          lines.any((l) => l.line == para.lines[last + 1])) {
        done.add(para.lines[++last]);
      }
      said.add(
        para.text.substring(para.at[slot], para.at[last] + para.len[last]),
      );
    }
    return said.join('\n');
  }

  // -------------------------------------------------------------------
  // Comments: what the person, or anybody else, put over the pages.

  final _comments = <int, List<PageComment>>{};
  List<PageComment>? _allComments;
  Future<void>? _commentsWork;
  bool _commentsOld = true;

  /// The comments of [page], if they are read already, from its head down.
  List<PageComment> commentsNow(int page) => _comments[page] ?? const [];

  /// The comments of all pages, as they were last read ([comments]).
  List<PageComment>? get allCommentsNow => _allComments;

  Future<List<PageComment>> _commentsOf([int? page]) async => [
    for (final c
        in (await engine.call('comments', {
              'doc': doc,
              'page': ?page,
            }))['comments']
            as List)
      PageComment.fromJson(c as Json),
  ];

  /// Reads the comments of all pages, when they are not known or changed.
  Future<void> comments() {
    if (!_commentsOld && _allComments != null) return Future.value();
    return _commentsWork ??= _serial(() async {
      try {
        _commentsOld = false;
        _allComments = await _commentsOf();
        _changed();
      } finally {
        _commentsWork = null;
      }
    });
  }

  /// Comment [was] among [now]: its number changes when another one goes.
  static PageComment? _sameAs(PageComment was, List<PageComment> now) {
    bool there(PageComment c) =>
        c.kind == was.kind &&
        (c.box.left - was.box.left).abs() < 1.5 &&
        (c.box.top - was.box.top).abs() < 1.5;
    return now.where((c) => c.comment == was.comment && there(c)).firstOrNull ??
        now.where((c) => there(c) && c.text == was.text).firstOrNull ??
        now
            .where((c) => c.comment == was.comment && c.kind == was.kind)
            .firstOrNull;
  }

  void _mayComment() {
    _mayChange();
    if (!info.mayComment) {
      throw const Refused(
        'This file\'s owner does not allow comments. With the owner password they can be made.',
      );
    }
  }

  /// The colour the next comment of each kind gets: the last one chosen.
  final _colors = <String, (double, double, double)>{
    'highlight': commentColors[0].$2,
    'note': commentColors[0].$2,
    'underline': commentColors[1].$2,
    'strike': commentColors[4].$2,
  };

  static List<double> _rgb((double, double, double) c) => [c.$1, c.$2, c.$3];

  /// Who the comments made here are by, as other readers show it; nobody when
  /// empty. The person says it in the settings.
  String author = '';

  /// The words in hand that can be marked: what is selected to read, what is
  /// selected of the text being typed, or the lines that are picked.
  List<Json> get _toMark {
    Json boxed(LinkPlace place) => {
      'page': place.page,
      'boxes': [
        for (final b in place.boxes) [b.left, b.top, b.right, b.bottom],
      ],
    };
    if (_typing != null) return [for (final p in typedPlaces) boxed(p)];
    return switch (_picked) {
      PickedText(:final page, :final quads, :final after) => [
        for (final (page, quads) in [
          (page, quads),
          for (final e in after.entries) (e.key, e.value),
        ])
          {
            'page': page,
            'quads': [for (final q in quads) q.points],
          },
      ],
      final PickedBlock b => [for (final p in placesOf(b)) boxed(p)],
      final PickedLine l => [for (final p in placesOf(l)) boxed(p)],
      _ => const [],
    };
  }

  /// Whether there are words in hand that [mark] would mark.
  bool get hasToMark => _toMark.isNotEmpty;

  /// Marks the words in hand as a comment of [kind]: highlight, underline or
  /// strike. With none in hand each drag marks some from now on
  /// ([PlacingMark]). With [write] the keys go to what it says.
  Future<void> mark(String kind, {bool write = false}) async {
    _mayComment();
    final parts = _toMark;
    if (parts.isEmpty) {
      placing = PlacingMark(kind);
      return;
    }
    final going = _placing is PlacingMark;
    await _addComment(
      _marked(kind),
      parts.first['page'] as int,
      {'kind': kind, 'parts': parts, 'color': _rgb(_colors[kind]!)},
      write: write,
      pick: !going,
    );
  }

  /// Marks what a drag went over ([PlacingMark]), once it is known; the next
  /// drag marks more.
  Future<void> markDragged(String kind) async {
    await _serial(() async {});
    if (_picked is! PickedText || _toMark.isEmpty) return;
    await mark(kind);
  }

  /// Puts a note at a point of [page], for the person to write in.
  Future<void> putNote(int page, double x, double y) {
    _mayComment();
    placing = null;
    return _addComment('Added a note', page, {
      'kind': 'note',
      'page': page,
      'x': x,
      'y': y,
      'color': _rgb(_colors['note']!),
    }, write: true);
  }

  static String _marked(String kind) => switch (kind) {
    'highlight' => 'Highlighted text',
    'underline' => 'Underlined text',
    _ => 'Struck text out',
  };

  /// Marks the words at [quads] of [page], with what an assistant says about
  /// them. The comment carries its name, as others who read the file see it.
  Future<void> markWords(
    int page,
    List<Quad> quads, {
    required String kind,
    String? text,
    required String by,
  }) {
    _mayComment();
    return _addComment(
      _marked(kind),
      page,
      {
        'kind': kind,
        'parts': [
          {
            'page': page,
            'quads': [for (final q in quads) q.points],
          },
        ],
        'color': _rgb(_colors[kind]!),
        if (text != null && text.isNotEmpty) 'text': text,
      },
      pick: false,
      by: by,
    );
  }

  /// Puts an assistant's note at a point of [page].
  Future<void> noteAt(
    int page,
    double x,
    double y,
    String text, {
    required String by,
  }) {
    _mayComment();
    return _addComment(
      'Added a note',
      page,
      {
        'kind': 'note',
        'page': page,
        'x': x,
        'y': y,
        'text': text,
        'color': _rgb(_colors['note']!),
      },
      pick: false,
      by: by,
    );
  }

  Future<void> _addComment(
    String what,
    int page,
    Json args, {
    bool write = false,
    bool pick = true,
    String by = you,
  }) async {
    final signed = by == you ? author : by;
    final all = {...args, if (signed.isNotEmpty) 'author': signed};
    if (by == you && _typing != null && _typing!.fresh == null) {
      // The typing goes on; its words are marked under it.
      await _besideTyping(what, page, () => _ask('addComment', all));
      return;
    }
    await _step(
      StepNote(what, by: by, page: page),
      () => _ask('addComment', all),
      repick: (r, _) async {
        final made = (r['made'] as List).first as Json;
        final now = _comments[page] = await _commentsOf(page);
        final one = now.where((c) => c.comment == made['comment']).firstOrNull;
        return !pick || one == null ? null : PickedComment(one, write: write);
      },
    );
    await extras(page);
  }

  /// Changes what [was] says, its colour, or where it is (a note).
  Future<void> changeComment(
    PageComment was, {
    String? text,
    (double, double, double)? color,
    (double, double)? at,
    String by = you,
  }) async {
    _mayComment();
    if (color != null) _colors[was.kind] = color;
    await _step(
      StepNote(
        at == null ? 'Changed a comment' : 'Moved a note',
        by: by,
        page: was.page,
      ),
      () => _onComment('changeComment', was, {
        'text': ?text,
        if (color != null) 'color': _rgb(color),
        if (at != null) ...{'x': at.$1, 'y': at.$2},
      }),
    );
    await extras(was.page);
  }

  Future<void> removeComment(PageComment was, {String by = you}) async {
    _mayComment();
    if (_picked case final PickedComment picked) picked._kept = true;
    await _step(
      StepNote('Removed a comment', by: by, page: was.page),
      () => _onComment('removeComment', was, const {}),
      repick: (_, _) async => null,
    );
    await extras(was.page);
  }

  Future<Json> _onComment(String op, PageComment was, Json args) async {
    final now = _sameAs(was, await _commentsOf(was.page));
    if (now == null) throw const Refused('That comment is no longer there.');
    return _ask(op, {'page': was.page, 'comment': now.comment, ...args});
  }

  /// What was written in the comment that is picked goes into the file.
  Future<void> keepDraft([Picked? picked]) async {
    final p = picked ?? _picked;
    if (p is! PickedComment || !p.edited) return;
    p._kept = true;
    await changeComment(p.comment, text: p.draft.trimRight());
  }

  /// The person goes on from what was picked.
  void _leave(Picked? was) {
    if (was is PickedComment && was.edited) {
      unawaited(keepDraft(was).catchError((_) {}));
    }
  }

  // -------------------------------------------------------------------
  // The contents, as the person changes them.

  void _mayArrange() {
    _mayChange();
    if (!info.mayArrange) {
      throw const Refused(
        'This file\'s owner does not allow its contents to be changed. With the owner password they can be.',
      );
    }
  }

  Future<Json> _contentsStep(String what, Json args, {String by = you}) {
    _mayArrange();
    return _step(StepNote(what, by: by), () => _ask('editContents', args));
  }

  /// Puts several entries in the contents as one step: {title, level, to:
  /// {page, y}} each, after what is there or, [anew], in its place.
  Future<void> addEntries(
    List<Json> list, {
    bool anew = false,
    String by = you,
  }) async {
    await _contentsStep(anew ? 'Made the contents' : 'Added to the contents', {
      'list': list,
      'anew': anew,
    }, by: by);
    await outline();
  }

  /// Puts an entry in the contents that leads to a height on [page]: after
  /// the last one that leads to a place before it, beside that.
  Future<void> addEntry(String title, int page, double y) async {
    _mayArrange();
    OutlineItem? before;
    void look(List<OutlineItem> items) {
      for (final o in items) {
        if (o.entry > 0 &&
            o.page >= 0 &&
            (o.page < page || (o.page == page && o.y <= y + 1))) {
          before = o;
        }
        look(o.children);
      }
    }

    look(await outline());
    await _contentsStep('Added to the contents', {
      'add': {
        'title': title,
        'to': {'page': page, 'y': y},
        'after': before?.entry ?? 0,
      },
    });
    await outline();
  }

  Future<void> renameEntry(OutlineItem item, String title, {String by = you}) =>
      _contentsStep('Renamed an entry of the contents', {
        'entry': item.entry,
        'title': title,
      }, by: by);

  /// Lets [item] lead to another place.
  Future<void> leadEntry(OutlineItem item, int page, double y) =>
      _contentsStep('Changed an entry of the contents', {
        'entry': item.entry,
        'to': {'page': page, 'y': y},
      });

  Future<void> removeEntry(OutlineItem item, {String by = you}) =>
      _contentsStep('Removed an entry of the contents', {
        'entry': item.entry,
        'remove': true,
      }, by: by);

  /// The entries whose own entries the window does not list, by their number.
  final closedEntries = <int>{};

  /// The ways [item] can go in the contents, and where each leads it.
  Map<EntryMove, Json> movesOf(OutlineItem item) {
    Map<EntryMove, Json>? found;
    void look(List<OutlineItem> items, OutlineItem? parent) {
      final i = items.indexWhere((o) => o.entry == item.entry);
      if (i < 0) {
        for (final o in items) {
          if (found == null) look(o.children, o);
        }
        return;
      }
      final under = parent?.entry ?? 0;
      found = {
        if (i > 0)
          EntryMove.up: {
            'under': under,
            'after': i > 1 ? items[i - 2].entry : 0,
          },
        if (i + 1 < items.length) EntryMove.down: {'after': items[i + 1].entry},
        if (i > 0)
          EntryMove.inward: {
            'under': items[i - 1].entry,
            'after': items[i - 1].children.lastOrNull?.entry ?? 0,
          },
        if (parent != null) EntryMove.outward: {'after': parent.entry},
      };
    }

    if (item.entry > 0) look(_outline ?? const [], null);
    return found ?? const {};
  }

  Future<void> moveEntry(OutlineItem item, EntryMove way) async {
    final to = movesOf(item)[way];
    if (to == null) return;
    await _contentsStep('Moved an entry of the contents', {
      'entry': item.entry,
      'move': to,
    });
  }

  // -------------------------------------------------------------------
  // Bookmarks: the person's own, beside the file and not in it.

  List<Bookmark>? _marks;

  /// The places the person bookmarked, in the order of the pages.
  List<Bookmark> get bookmarks {
    if (locked) return const [];
    return _marks ??= [
      for (final m in _store.of(path, info.id))
        if (m.page >= 0 && m.page < pageCount) m,
    ];
  }

  set bookmarks(List<Bookmark> value) {
    _marks = [...value]
      ..sort((a, b) {
        final pages = a.page.compareTo(b.page);
        return pages != 0 ? pages : (a.y ?? -1).compareTo(b.y ?? -1);
      });
    _store.keep(path, info.id, _marks!);
    _changed();
  }

  /// The bookmark of [page] as a whole, if it has one.
  Bookmark? pageMark(int page) =>
      bookmarks.where((m) => m.page == page && m.y == null).firstOrNull;

  /// Bookmarks [page], or takes its bookmark away.
  void toggleBookmark(int page) {
    final had = pageMark(page);
    bookmarks = [
      for (final m in bookmarks)
        if (!identical(m, had)) m,
      if (had == null) Bookmark(page, 'Page ${page + 1}'),
    ];
  }

  // -------------------------------------------------------------------
  // The file's own text, for what is made of a place.

  /// The line at a height of [page], or the next one under it: its words, to
  /// call a place there by, and the height just over it. What leads there goes
  /// with that line then.
  Future<({String words, double y})> lineFrom(int page, double y) async {
    final lines = (await model(page)).lines.where(
      (l) => l.text.trim().isNotEmpty && l.quad.bounds.bottom > y + 2,
    );
    if (lines.isEmpty) return (words: '', y: y);
    final top = lines.reduce(
      (a, b) => b.quad.bounds.top < a.quad.bounds.top ? b : a,
    );
    final words = top.text.trim();
    return (
      words: words.length <= 80
          ? words
          : '${words.substring(0, 80).trimRight()}…',
      y: math.max(0.0, top.quad.bounds.top - 2),
    );
  }

  // -------------------------------------------------------------------
  // Search.

  String _query = '';
  List<SearchHit> _hits = const [];
  int _hitAt = -1;
  bool _moreHits = false;

  String get query => _query;
  List<SearchHit> get hits => _hits;

  /// The hit the viewer stands on, or -1.
  int get hitAt => _hitAt;

  /// Whether there were more hits than are listed.
  bool get moreHits => _moreHits;

  /// Looks for [text] in the whole document and goes to the first hit at
  /// or after the page in view. An empty [text] clears the search.
  Future<void> search(String text, {bool go = true}) async {
    final query = text.trim();
    _query = query;
    if (query.isEmpty || locked) {
      _hits = const [];
      _hitAt = -1;
      _moreHits = false;
      _changed();
      return;
    }
    final r = await _serial(
      () => engine.call('search', {'doc': doc, 'query': query}),
    );
    if (query != _query) return; // another search was asked for meanwhile
    _hits = [for (final h in r['hits'] as List) SearchHit.fromJson(h as Json)];
    _moreHits = r['more'] == true;
    _hitAt = _hits.indexWhere((h) => h.page >= _page);
    if (_hitAt < 0 && _hits.isNotEmpty) _hitAt = 0;
    if (go) _showHit();
    _changed();
  }

  /// Goes [by] hits on (or back), round the ends.
  void nextHit([int by = 1]) {
    if (_hits.isEmpty) return;
    _hitAt = (_hitAt + by) % _hits.length;
    if (_hitAt < 0) _hitAt += _hits.length;
    _showHit();
    _changed();
  }

  void showHit(int index) {
    if (index < 0 || index >= _hits.length) return;
    _hitAt = index;
    _showHit();
    _changed();
  }

  void _showHit() {
    if (_hitAt < 0 || _hitAt >= _hits.length) return;
    final hit = _hits[_hitAt];
    goTo(hit.page, y: hit.quads.first.bounds.top);
  }

  /// The places [text] is found from page [from] on, without touching what
  /// the window searched for (an assistant's search).
  Future<List<SearchHit>> find(
    String text, {
    int from = 0,
    int limit = 50,
  }) async {
    final r = await _serial(
      () => engine.call('search', {
        'doc': doc,
        'query': text,
        'from': from,
        'limit': limit,
      }),
    );
    return [for (final h in r['hits'] as List) SearchHit.fromJson(h as Json)];
  }

  /// [page], or the part [clip] of it (in points), as a PNG in base64.
  Future<Json> picture(int page, {double scale = 1, List<double>? clip}) =>
      _serial(
        () => engine.call('picture', {
          'doc': doc,
          'page': page,
          'scale': scale,
          'clip': ?clip,
        }),
      );

  // -------------------------------------------------------------------
  // Changes. Each is one step that Undo takes back.

  History get history => _history;

  /// Whether there are changes that are not saved yet.
  bool get changed =>
      _history.changed ||
      switch (_picked) {
        final PickedComment c => c.edited,
        _ => false,
      };
  bool get canUndo => _history.canUndo;
  bool get canRedo => _history.canRedo;

  /// What each step was, beside the engine's own list of them.
  final _notes = <StepNote>[];

  /// The step Undo would take back, and the one Redo would put back.
  StepNote? get lastStep =>
      _history.position > 0 && _history.position <= _notes.length
      ? _notes[_history.position - 1]
      : null;
  StepNote? get nextStep =>
      _history.position < _notes.length ? _notes[_history.position] : null;

  /// Every step taken, oldest first, and how many of them stand now.
  List<StepNote> get steps => List.unmodifiable(_notes);
  int get stepsStanding => _history.position;

  Future<void> _refreshHistory() async {
    _history = History.fromJson(await engine.call('history', {'doc': doc}));
    _info = DocInfo.fromJson(await engine.call('info', {'doc': doc}));
  }

  void _mayChange() {
    if (locked) throw const Refused('This file needs its password first.');
  }

  /// Typing is refused before the first key, and not at each of them.
  void _mayType() {
    _mayChange();
    if (!info.mayChange) {
      throw const Refused(
        'This file\'s owner does not allow changes. With the owner password they can be made.',
      );
    }
  }

  /// Words for the step that was taken last.
  void _noteStep(StepNote note) {
    final at = _history.position;
    if (at < 1) return;
    if (_notes.length >= at) _notes.removeRange(at - 1, _notes.length);
    while (_notes.length < at - 1) {
      _notes.add(const StepNote('Changed the file'));
    }
    _notes.add(note);
  }

  /// Runs one change and notes it as a step. What is picked stays picked, or
  /// is what [repick] makes of it: found before the window hears of the
  /// change, so that it does not let go of it for a moment.
  Future<T> _step<T>(
    StepNote note,
    Future<T> Function() change, {
    bool Function(T result)? made,
    Future<Picked?> Function(T result, Picked? had)? repick,
  }) async {
    final page = note.page;
    final basis = page == null ? null : _models[page]?.revision;
    await _finish();
    return _stepNow(note, change, made: made, repick: repick, basis: basis);
  }

  Future<T> _stepNow<T>(
    StepNote note,
    Future<T> Function() change, {
    bool Function(T result)? made,
    Future<Picked?> Function(T result, Picked? had)? repick,
    int? basis,
  }) => _serial(() async {
    _mayChange();
    final before = _history.position;
    final T result;
    final page = note.page;
    _basis = page == null || basis == null
        ? null
        : (page: page, revision: basis);
    try {
      result = await change();
    } finally {
      _basis = null;
      await _renew(also: note.page);
      await _refreshHistory();
    }
    if (_history.position > before && (made?.call(result) ?? true)) {
      _noteStep(note);
    }
    if (repick != null) {
      _picked = await repick(result, _picked);
    } else {
      _pickAgain();
    }
    if (_query.isNotEmpty) unawaited(search(_query, go: false));
    _changed();
    return result;
  });

  /// What was picked may have moved or gone: it is picked again from the
  /// page as it is now.
  void _pickAgain() {
    final picked = _picked;
    _picked = null;
    if (picked is PickedDrawing) {
      unawaited(
        model(picked.page).then((m) {
          if (_picked == null && picked.drawing.drawing < m.drawings.length) {
            _picked = PickedDrawing(
              picked.page,
              m.drawings[picked.drawing.drawing],
            );
            _changed();
          }
        }, onError: (_) {}),
      );
    }
    if (picked is PickedBlock) {
      unawaited(
        model(picked.page).then((m) {
          final now = [for (final l in picked.lines) ?_again(m, l)];
          final at = _again(m, picked.at);
          if (_picked != null ||
              at == null ||
              now.length != picked.lines.length) {
            return;
          }
          final again = PickedBlock(
            picked.page,
            now,
            at,
            narrowed: picked.narrowed,
          );
          _picked = again;
          _changed();
          unawaited(_askAbout(again));
        }, onError: (_) {}),
      );
    }
    if (picked is PickedSeveral) {
      unawaited(
        model(picked.page).then((m) {
          final lines = [for (final l in picked.lines) ?_again(m, l)];
          final drawings = [
            for (final was in picked.drawings)
              ?m.drawings.where((d) => _sameShape(d, was)).firstOrNull,
          ];
          if (_picked != null ||
              lines.length != picked.lines.length ||
              drawings.length != picked.drawings.length) {
            return;
          }
          _picked = PickedSeveral(picked.page, lines, drawings, picked.things);
          _changed();
        }, onError: (_) {}),
      );
    }
    if (picked is PickedLine) {
      unawaited(
        model(picked.page).then((m) {
          final line = _again(m, picked.line);
          if (_picked == null && line != null) {
            _picked = PickedLine(picked.page, line);
            _changed();
          }
        }, onError: (_) {}),
      );
    }
    if (picked is PickedComment) {
      unawaited(
        extras(picked.page).then((_) {
          final now = _sameAs(picked.comment, commentsNow(picked.page));
          if (_picked == null && now != null) {
            _picked = PickedComment(now);
            _changed();
          }
        }, onError: (_) {}),
      );
    }
    if (picked is PickedField) {
      unawaited(
        extras(picked.page).then((_) {
          final field = fieldsNow(
            picked.page,
          ).where((f) => f.widget == picked.field.widget).firstOrNull;
          if (_picked == null && field != null) {
            _picked = PickedField(picked.page, field);
            _changed();
          }
        }, onError: (_) {}),
      );
    }
  }

  /// Whether [d] is [was], moved by ([dx], [dy]).
  static bool _sameShape(
    PageDrawing d,
    PageDrawing was, {
    double dx = 0,
    double dy = 0,
  }) {
    final from = was.quad.bounds, to = d.quad.bounds;
    return (to.left - from.left - dx).abs() < 1 &&
        (to.top - from.top - dy).abs() < 1 &&
        (to.right - from.right - dx).abs() < 1 &&
        (to.bottom - from.bottom - dy).abs() < 1;
  }

  /// Line [was] on the page as it is now, where lines may have other
  /// numbers: the nearest one that reads the same, or the one that stands
  /// where it stood (its own text was changed).
  static PageLine? _again(PageModel m, PageLine was) {
    final from = was.quad.bounds;
    PageLine? same, there;
    var nearest = double.infinity;
    for (final l in m.lines) {
      final to = l.quad.bounds;
      final d = (to.left - from.left).abs() + (to.bottom - from.bottom).abs();
      if (l.text == was.text && d < nearest) {
        same = l;
        nearest = d;
      }
      if (d < 1.5) there ??= l;
    }
    return same ?? there;
  }

  /// Changes the text of line [line] on [page] to [text]. [fit] is `auto`
  /// (keep the right edge of a justified line, otherwise let the end move),
  /// `keep` or `shift`.
  Future<EditResult> editLine(
    int page,
    int line,
    String text, {
    String fit = 'auto',
    String by = you,
  }) => _step(
    StepNote(
      text.trim().isEmpty ? 'Removed a line' : 'Changed text',
      by: by,
      page: page,
    ),
    () async => EditResult.fromJson(
      await _ask('editLine', {
        'page': page,
        'line': line,
        'text': text,
        'fit': fit,
      }),
    ),
    made: (r) => r.changed,
  );

  /// Takes lines or drawings off [page].
  Future<void> remove(
    int page, {
    List<int> lines = const [],
    List<int> drawings = const [],
    String by = you,
  }) => _step(
    StepNote(
      drawings.isNotEmpty && lines.isEmpty
          ? 'Removed a picture'
          : 'Removed text',
      by: by,
      page: page,
    ),
    () => _ask('remove', {
      'page': page,
      if (lines.isNotEmpty) 'lines': lines,
      if (drawings.isNotEmpty) 'drawings': drawings,
    }),
    repick: (_, _) async => null,
  );

  /// Moves lines or drawings of [page] by ([dx], [dy]) points.
  Future<void> move(
    int page, {
    List<int> lines = const [],
    List<int> drawings = const [],
    required double dx,
    required double dy,
    String by = you,
  }) => _step(
    StepNote(
      drawings.isNotEmpty && lines.isEmpty ? 'Moved a picture' : 'Moved text',
      by: by,
      page: page,
    ),
    () => _ask('move', {
      'page': page,
      if (lines.isNotEmpty) 'lines': lines,
      if (drawings.isNotEmpty) 'drawings': drawings,
      'dx': dx,
      'dy': dy,
    }),
    repick: lines.isEmpty ? null : (_, had) => _movedPick(had, page, dx, dy),
  );

  /// Moves what is picked by ([dx], [dy]) points, all of it as one step.
  Future<void> movePicked(Picked picked, double dx, double dy) async {
    final (lines, drawings) = _numbersOf(picked);
    if (lines.isEmpty && drawings.isEmpty) return;
    await move(picked.page, lines: lines, drawings: drawings, dx: dx, dy: dy);
  }

  /// Takes what is picked off its page. False when it is nothing that can be.
  Future<bool> removePicked(Picked picked) async {
    final (lines, drawings) = _numbersOf(picked);
    if (lines.isEmpty && drawings.isEmpty) return false;
    await remove(picked.page, lines: lines, drawings: drawings);
    return true;
  }

  static (List<int>, List<int>) _numbersOf(Picked picked) => switch (picked) {
    PickedLine(:final line) => ([line.line], const []),
    PickedBlock(:final lines) => ([for (final l in lines) l.line], const []),
    PickedDrawing(:final drawing) => (const [], [drawing.drawing]),
    PickedSeveral(:final lines, :final drawings) => (
      [for (final l in lines) l.line],
      [for (final d in drawings) d.drawing],
    ),
    _ => (const [], const []),
  };

  /// What was picked, after lines of [page] were moved by ([dx], [dy]).
  /// Lines are numbered as they stand on the page, so a moved line may have
  /// another number now: it is found again where it went.
  Future<Picked?> _movedPick(
    Picked? had,
    int page,
    double dx,
    double dy,
  ) async {
    if (had == null || had.page != page) return had;
    final m = await _have(page);
    PageLine? moved(PageLine was) {
      final from = was.quad.bounds;
      for (final l in m.lines) {
        final to = l.quad.bounds;
        if (l.text == was.text &&
            (to.left - from.left - dx).abs() < 1.5 &&
            (to.top - from.top - dy).abs() < 1.5) {
          return l;
        }
      }
      return null;
    }

    if (had is PickedBlock) {
      final now = [for (final l in had.lines) ?moved(l)];
      final at = moved(had.at);
      if (now.length != had.lines.length || at == null) return null;
      return PickedBlock(
        page,
        now,
        at,
        narrowed: had.narrowed,
        para: await _paragraph(page, at.line),
      );
    }
    if (had is PickedSeveral) {
      final lines = [for (final l in had.lines) ?moved(l)];
      final drawings = [
        for (final was in had.drawings)
          ?m.drawings
              .where((d) => _sameShape(d, was, dx: dx, dy: dy))
              .firstOrNull,
      ];
      return lines.length != had.lines.length ||
              drawings.length != had.drawings.length
          ? null
          : PickedSeveral(page, lines, drawings, had.things);
    }
    if (had is PickedLine) {
      final line = moved(had.line);
      return line == null ? null : PickedLine(page, line);
    }
    return null;
  }

  /// Puts the picture in [file] on [page] with its top left corner at
  /// ([x], [y]), [width] points wide (as large as it is, or half the page,
  /// without one), and picks it. A [signature] is a picture like any other
  /// to the file; the step says what it is.
  Future<void> putPicture(
    int page,
    String file, {
    required double x,
    required double y,
    double? width,
    bool signature = false,
    String by = you,
  }) async {
    final r = await _step(
      StepNote(
        signature ? 'Added a signature' : 'Added a picture',
        by: by,
        page: page,
      ),
      () => _ask('insertImage', {
        'page': page,
        'path': file,
        'x': x,
        'y': y,
        'width': ?width,
        if (signature) 'as': 'signature',
      }),
      repick: (_, _) async => null,
    );
    if (_placing case PlacingPicture(
      file: final waiting,
    ) when waiting == file) {
      _letGo();
    }
    final m = await model(page);
    final index = r['drawing'] as int? ?? -1;
    if (!_disposed && by == you && index >= 0 && index < m.drawings.length) {
      // It is in hand at once, to be dragged and sized.
      _tool = Tool.edit;
      _picked = PickedDrawing(page, m.drawings[index]);
    }
    _changed();
  }

  /// New text on [page], all at once (what an assistant suggests): its top
  /// left corner at ([x], [y]).
  Future<void> addText(
    int page,
    String text, {
    required double x,
    required double y,
    double? width,
    String? font,
    double? size,
    bool bold = false,
    bool italic = false,
    String by = you,
  }) => _step(
    StepNote('Added text', by: by, page: page),
    () => _ask('insertText', {
      'page': page,
      'x': x,
      'y': y,
      'text': text,
      'width': ?width,
      'font': ?font,
      'size': ?size,
      if (bold) 'bold': true,
      if (italic) 'italic': true,
    }),
  );

  /// What stands on [page] of the paragraph [line] is in now reads [text].
  /// An assistant reads page by page: what stands on another one is not its
  /// to leave out.
  Future<void> setParagraph(
    int page,
    int line,
    String text, {
    String by = you,
  }) => _step<Json>(
    StepNote('Changed text', by: by, page: page),
    () => _ask('type', {
      'page': page,
      'line': line,
      'text': text,
      'within': 'page',
    }),
    made: (r) => r['changed'] == true,
  );

  /// Sets what stands on [page] of the paragraph [line] is in, or the part
  /// of that between [from] and [to], in another font.
  Future<void> setFont(
    int page,
    int line, {
    int? from,
    int? to,
    String? font,
    double? size,
    bool? bold,
    bool? italic,
    String by = you,
  }) => _step(
    StepNote('Changed the font', by: by, page: page),
    () => _ask('style', {
      'page': page,
      'line': line,
      if (from != null && to != null && to > from) ...{'from': from, 'to': to},
      'font': ?font,
      'size': ?size,
      'bold': ?bold,
      'italic': ?italic,
      'within': 'page',
    }),
  );

  /// Lets the block of the paragraph [line] is in reach from [left] to
  /// [right]; its text is set anew to fit.
  Future<void> setBlock(
    int page,
    int line, {
    double? left,
    double? right,
    String by = you,
  }) => _step(
    StepNote('Resized a paragraph', by: by, page: page),
    () => _ask('shape', {
      'page': page,
      'line': line,
      'left': ?left,
      'right': ?right,
    }),
  );

  /// Gives drawing [drawing] of [page] a new place and size.
  Future<void> resize(int page, int drawing, Box box, {String by = you}) =>
      _step(
        StepNote('Resized a picture', by: by, page: page),
        () => _ask('place', {
          'page': page,
          'drawing': drawing,
          'box': box.toJson(),
        }),
      );

  /// Puts the picture in [file] where drawing [drawing] of [page] is.
  Future<void> replaceImage(
    int page,
    int drawing,
    String file, {
    String by = you,
  }) => _step(
    StepNote('Replaced a picture', by: by, page: page),
    () =>
        _ask('replaceImage', {'page': page, 'drawing': drawing, 'path': file}),
  );

  /// The picture [drawing] of [page] as the file holds it: 'jpg' when it is
  /// a JPEG that can be written byte for byte, else 'png', and its size in
  /// pixels. With [to], it is written to that file; the PDF is not changed.
  Future<({String format, int width, int height})> exportPicture(
    int page,
    int drawing, {
    String? to,
  }) async {
    final r = await engine.call('exportImage', {
      'doc': doc,
      'page': page,
      'drawing': drawing,
      'path': ?to,
    });
    return (
      format: r['format'] as String? ?? 'png',
      width: r['width'] as int? ?? 0,
      height: r['height'] as int? ?? 0,
    );
  }

  /// Fills in form field [widget] of [page]: [value] for text and lists,
  /// [on] for a box to tick.
  Future<void> setField(
    int page,
    int widget, {
    String? value,
    bool? on,
    String by = you,
  }) => _step(
    StepNote('Filled in a field', by: by, page: page),
    () => _ask('field', {
      'page': page,
      'widget': widget,
      'value': ?value,
      'on': ?on,
    }),
  );

  /// Goes from field [at] to the next one of the form, or [back] to the one
  /// before, over all pages and round the ends. With [value], what was typed
  /// is filled in first.
  Future<void> nextField(
    PickedField at, {
    bool back = false,
    String? value,
  }) async {
    if (value != null && value != at.field.value) {
      await setField(at.page, at.field.widget, value: value);
    }
    for (var turn = 0; turn <= pageCount; turn++) {
      final page = (at.page + (back ? -turn : turn)) % pageCount;
      await extras(page);
      if (_disposed) return;
      var fields = fieldsNow(page).where((f) => f.fillable).toList();
      if (back) fields = fields.reversed.toList();
      if (turn == 0) {
        final here = fields.indexWhere((f) => f.widget == at.field.widget);
        fields = fields.sublist(here + 1);
      }
      if (fields.firstOrNull case final next?) {
        pick(PickedField(page, next));
        look.value = (page: page, box: next.box);
        return;
      }
    }
  }

  Future<StepNote?> undo() => _undoRedo('undo');
  Future<StepNote?> redo() => _undoRedo('redo');

  /// Takes the last step back, or puts it back; answers which step it was.
  /// What was typed last is a step like any other. Typing goes on where the
  /// step was taken; it ends when that was not in a paragraph's text.
  Future<StepNote?> _undoRedo(String op) async {
    if (_shaping != null) await endShaping();
    return _serial(() async {
      _mayChange();
      final t = _typing;
      while (t != null && !t.settled) {
        await _retype(t);
      }
      final undo = op == 'undo';
      final note = undo ? lastStep : nextStep;
      final steps = _history.position;
      final place = undo ? note?.before : note?.after;
      PagePara? para;
      try {
        await _ask(op);
        if (t != null && place != null) {
          para = await _paragraph(place.page, place.line);
        }
      } finally {
        // Whatever came of it: the step is taken back, and a typing that
        // stood on it ends unless its paragraph was found again.
        if (para == null) _typing = null;
        await _renew(need: para?.pages ?? const []);
        await _refreshHistory();
      }
      if (_history.position == steps) {
        _changed();
        return null;
      }
      _picked = null;
      if (t != null && para != null) {
        _goOn(t, para, para.text, base: place!.at, extent: place.at);
      } else {
        _typing = null;
      }
      if (_query.isNotEmpty) unawaited(search(_query, go: false));
      _changed();
      return note ?? const StepNote('A change');
    });
  }

  /// Writes the document to its own file, or to [to]. [protect] is `keep`
  /// (as the file was), `none`, or `password` with [password].
  Future<String> save({
    String? to,
    String protect = 'keep',
    String? password,
  }) => _keepingTyping(
    () => _saveNow(to: to, protect: protect, password: password),
  );

  /// Runs [work] on the file with all that was typed in it. The typing goes
  /// on after it where it was.
  Future<T> _keepingTyping<T>(Future<T> Function() work) async {
    final t = _typing;
    await _finish();
    try {
      return await work();
    } finally {
      if (t != null && t.trouble == null && t.para.lines.isNotEmpty) {
        await _resume(t).catchError((_) {});
      }
    }
  }

  /// Types on in the paragraph [t] ended in, unless it reads otherwise now or
  /// the person has gone on to something else.
  Future<void> _resume(Typing t) => _serial(() async {
    bool elsewhere() =>
        _typing != null || _picked != null || _placing != null || locked;
    if (elsewhere() || _tool != Tool.edit) return;
    final para = await _paragraph(t.para.pages.first, t.para.lines.first);
    if (para.text != t.want || elsewhere()) return;
    await _renew(need: para.pages);
    _typing = Typing(para.pages.first, para.lines.first, para, _headOf(para))
      ..base = t.base
      ..extent = t.extent;
    _changed();
  });

  Future<String> _saveNow({
    String? to,
    String protect = 'keep',
    String? password,
  }) => _serial(() async {
    _mayChange();
    busy.value = 'Saving';
    try {
      final r = await engine.call('save', {
        'doc': doc,
        'path': ?to,
        'protect': protect,
        if (protect == 'password') 'userPassword': password ?? '',
      });
      final from = _info.path, had = bookmarks;
      await _refreshHistory();
      // Saved under another name: that file has them too.
      if (had.isNotEmpty && !p.equals(from, _info.path)) {
        _store.keep(_info.path, _info.id, had);
      }
      _changed();
      return r['path'] as String;
    } finally {
      busy.value = null;
    }
  });

  /// Writes a copy to [to] and leaves this window on the file it has, with
  /// whatever is not saved there yet.
  Future<String> saveCopy(String to) => _keepingTyping(() => _saveCopyNow(to));

  Future<String> _saveCopyNow(String to) => _serial(() async {
    _mayChange();
    busy.value = 'Saving a copy';
    try {
      final r = await engine.call('save', {
        'doc': doc,
        'path': to,
        'copy': true,
      });
      return r['path'] as String;
    } finally {
      busy.value = null;
    }
  });

  // -------------------------------------------------------------------
  // What assistants suggest.

  final _suggestions = <Suggestion>[];
  int _suggestionSeq = 0;

  /// Every suggestion made in this window, oldest first.
  List<Suggestion> get suggestions => List.unmodifiable(_suggestions);

  /// Those that wait for the person.
  List<Suggestion> get waiting => [
    for (final s in _suggestions)
      if (s.waiting) s,
  ];

  final _findings = <Finding>[];
  int _findingSeq = 0;

  /// What assistants took out of this file for the person, oldest first.
  List<Finding> get findings => List.unmodifiable(_findings);
  String nextFindingId() => 'f${++_findingSeq}';

  void addFinding(Finding finding) {
    _findings.add(finding);
    _changed();
  }

  void removeFinding(Finding finding) {
    if (_findings.remove(finding)) _changed();
  }

  /// The person opened [finding].
  void sawFinding(Finding finding) {
    if (finding.seen) return;
    finding.seen = true;
    _changed();
  }

  /// The tables of [page].
  Future<List<PageTable>> tables(int page) => _serial(
    () async => [
      for (final t
          in (await engine.call('tables', {'doc': doc, 'page': page}))['tables']
              as List)
        PageTable.fromJson(t as Json),
    ],
  );

  Suggestion? suggestion(String id) {
    for (final s in _suggestions) {
      if (s.id == id) return s;
    }
    return null;
  }

  String nextSuggestionId() => 's${++_suggestionSeq}';

  void addSuggestion(Suggestion suggestion) {
    _tellApart(suggestion);
    _suggestions.add(suggestion);
    _changed();
  }

  /// The assistant takes its own suggestion back.
  bool withdraw(String id, String by) {
    final s = suggestion(id);
    if (s == null || s.by != by || !s.waiting) return false;
    s.state = SuggestionState.withdrawn;
    _changed();
    return true;
  }

  void dismiss(Suggestion s) {
    if (!s.waiting) return;
    s.state = SuggestionState.dismissed;
    _changed();
  }

  /// Makes the change [s] suggests. It is found again on the page as it is
  /// now; if what it was about has changed since, it is marked as no longer
  /// fitting and nothing is changed.
  Future<void> accept(Suggestion s) async {
    // A second press while the first one is still at it changes nothing.
    if (!s.waiting || !_accepting.add(s.id)) return;
    try {
      // What was being typed may still move lines: they are looked for after.
      await _finish();
      await _accept(s);
    } finally {
      _accepting.remove(s.id);
    }
  }

  final _accepting = <String>{};

  Future<void> _accept(Suggestion s) async {
    void stale(String why) {
      s.state = SuggestionState.stale;
      s.note = why;
      _changed();
    }

    try {
      final m = await model(s.page);
      double? number(String key) => (s.change[key] as num?)?.toDouble();
      switch (s.kind) {
        case 'paragraph' || 'font' || 'move'
            when s.change['target'] == 'paragraph':
          final lines = _paraFor(m, s);
          if (lines == null) {
            return stale('The text there has changed since it was suggested.');
          }
          if (s.kind == 'paragraph') {
            await setParagraph(
              s.page,
              lines.first.line,
              s.after ?? '',
              by: s.by,
            );
          } else if (s.kind == 'move') {
            await move(
              s.page,
              lines: [for (final l in lines) l.line],
              dx: number('dx')!,
              dy: number('dy')!,
              by: s.by,
            );
          } else {
            int? from, to;
            if (s.change['find'] case final String find) {
              from = (s.before ?? '').indexOf(find);
              if (from < 0) {
                return stale('The text there has changed since.');
              }
              to = from + find.length;
            }
            await setFont(
              s.page,
              lines.first.line,
              from: from,
              to: to,
              font: s.change['font'] as String?,
              size: number('size'),
              bold: s.change['bold'] as bool?,
              italic: s.change['italic'] as bool?,
              by: s.by,
            );
          }
        case 'add':
          await addText(
            s.page,
            s.change['text'] as String,
            x: number('x')!,
            y: number('y')!,
            width: number('width'),
            font: s.change['font'] as String?,
            size: number('size'),
            bold: s.change['bold'] == true,
            italic: s.change['italic'] == true,
            by: s.by,
          );
        case 'place':
          await putPicture(
            s.page,
            s.change['path'] as String,
            x: number('x')!,
            y: number('y')!,
            width: number('width'),
            by: s.by,
          );
        case 'text' || 'remove' || 'move' when s.change['target'] == 'line':
          final line = _lineFor(m, s);
          if (line == null) {
            return stale('The text there has changed since it was suggested.');
          }
          if (s.kind == 'text') {
            await editLine(
              s.page,
              line.line,
              s.after ?? '',
              fit: s.change['fit'] as String? ?? 'auto',
              by: s.by,
            );
          } else if (s.kind == 'remove') {
            await remove(s.page, lines: [line.line], by: s.by);
          } else {
            await move(
              s.page,
              lines: [line.line],
              dx: (s.change['dx'] as num).toDouble(),
              dy: (s.change['dy'] as num).toDouble(),
              by: s.by,
            );
          }
        case 'remove' || 'move' || 'picture' || 'resize':
          final drawing = _drawingFor(m, s);
          if (drawing == null) {
            return stale('The picture there has changed since.');
          }
          if (s.kind == 'resize') {
            await resize(
              s.page,
              drawing.drawing,
              Box.fromJson(s.change['box']),
              by: s.by,
            );
          } else if (s.kind == 'remove') {
            await remove(s.page, drawings: [drawing.drawing], by: s.by);
          } else if (s.kind == 'move') {
            await move(
              s.page,
              drawings: [drawing.drawing],
              dx: (s.change['dx'] as num).toDouble(),
              dy: (s.change['dy'] as num).toDouble(),
              by: s.by,
            );
          } else {
            await replaceImage(
              s.page,
              drawing.drawing,
              s.change['path'] as String,
              by: s.by,
            );
          }
        case 'field':
          await extras(s.page);
          final field = fieldsNow(s.page)
              .where((f) => f.name == s.change['name'])
              .elementAtOrNull(s.change['nth'] as int? ?? 0);
          if (field == null) return stale('That field is not there any more.');
          await setField(
            s.page,
            field.widget,
            value: s.change['value'] as String?,
            on: s.change['on'] as bool?,
            by: s.by,
          );
        case 'comment':
          final was = s.change['was'] as PageComment?;
          if (was != null) {
            s.change['remove'] == true
                ? await removeComment(was, by: s.by)
                : await changeComment(was, text: s.after ?? '', by: s.by);
          } else if (s.change['find'] case final String find) {
            final quads = await _wordsFor(s, find);
            if (quads == null) {
              return stale('Those words are not there any more.');
            }
            await markWords(
              s.page,
              quads,
              kind: s.change['kind'] as String,
              text: s.after,
              by: s.by,
            );
          } else {
            await noteAt(
              s.page,
              number('x')!,
              number('y')!,
              s.after ?? '',
              by: s.by,
            );
          }
        case 'link':
          if (s.change['was'] case final PageLink was) {
            await extras(s.page);
            final now = linksNow(s.page)
                .where((l) => l.link >= 0 && _apart(l.box, was.box) < 2)
                .firstOrNull;
            if (now == null) return stale('That link is not there any more.');
            await removeLink(s.page, now, by: s.by);
          } else {
            final quads = await _wordsFor(s, s.change['find'] as String);
            if (quads == null) {
              return stale('Those words are not there any more.');
            }
            await extras(s.page);
            await putLink(
              [
                (page: s.page, boxes: [for (final q in quads) q.bounds]),
              ],
              (
                uri: s.change['uri'] as String?,
                page: s.change['to'] as int?,
                y: number('y'),
              ),
              by: s.by,
            );
          }
        case 'contents':
          if (s.change['list'] case final List list) {
            await addEntries(
              list.cast<Json>(),
              anew: s.change['anew'] == true,
              by: s.by,
            );
          } else {
            final entry = s.change['entry'] as int;
            OutlineItem? found;
            void look(List<OutlineItem> items) {
              for (final o in items) {
                if (o.entry == entry && o.title == s.before) found = o;
                look(o.children);
              }
            }

            look(await outline());
            if (found == null) {
              return stale('That entry has changed since.');
            }
            s.change['remove'] == true
                ? await removeEntry(found!, by: s.by)
                : await renameEntry(found!, s.after!, by: s.by);
          }
        case 'block':
          final lines = _paraFor(m, s);
          if (lines == null) {
            return stale('The text there has changed since it was suggested.');
          }
          await setBlock(
            s.page,
            lines.first.line,
            left: number('left'),
            right: number('right'),
            by: s.by,
          );
        default:
          return stale('Palimpsest does not know this kind of change.');
      }
      s.state = SuggestionState.accepted;
      _changed();
    } on EngineError catch (e) {
      if (const {'no-item', 'stale', 'not-found'}.contains(e.code)) {
        return stale(e.message);
      }
      rethrow;
    }
  }

  /// The words [find] that [s] is about, as they stand on its page now: the
  /// only ones, or those of several that stand where it was suggested for.
  Future<List<Quad>?> _wordsFor(Suggestion s, String find) async {
    final hits = await wordsOn(s.page, find);
    if (hits.length == 1) return hits.single.quads;
    final where = s.where;
    if (where == null) return null;
    return hits
        .where((h) => _apart(h.quads.first.bounds, where) < 2)
        .firstOrNull
        ?.quads;
  }

  /// Every place [page] has the words [find], in the order they are read.
  Future<List<SearchHit>> wordsOn(int page, String find) async => [
    for (final hit in await this.find(find, from: page, limit: 400))
      if (hit.page == page) hit,
  ];

  /// Where [s] is on its page now: a box for each line it is about, or the
  /// place it was suggested for.
  List<Box> marksOf(Suggestion s) {
    final m = _models[s.page];
    if (s.boxes.isNotEmpty) return s.boxes;
    if (m != null && s.before != null && s.change.containsKey('target')) {
      final lines = s.change['target'] == 'paragraph'
          ? _paraFor(m, s)
          : [?_lineFor(m, s)];
      if (lines != null && lines.isNotEmpty) {
        return [for (final l in lines) l.quad.bounds];
      }
    }
    return [?s.where];
  }

  /// The line [s] was about, as it stands now.
  PageLine? _lineFor(PageModel m, Suggestion s) => _found([
    for (final line in m.lines)
      if (line.text == s.before) line,
  ], s);

  /// The paragraph [s] was about: its lines as they stand now.
  List<PageLine>? _paraFor(PageModel m, Suggestion s) {
    final first = _found(_startsOf(m, s), s);
    if (first == null) return null;
    return [
      for (final i in m.paraOf(first)?.lines ?? [first.line])
        if (i < m.lines.length) m.lines[i],
    ];
  }

  /// The first line of each paragraph that reads as the one [s] is about.
  static List<PageLine> _startsOf(PageModel m, Suggestion s) => [
    for (final line in m.lines)
      if (m.paraOf(line) case final para
          when (para == null ||
                  para.lines.isEmpty ||
                  para.lines.first == line.line) &&
              (para?.text ?? line.text) == s.before)
        line,
  ];

  /// The one [s] was about among the lines that read like it: the only one;
  /// where there were several, the same one in their order. Once one of them
  /// is gone nothing says which, unless one still stands where it stood.
  static PageLine? _found(List<PageLine> alike, Suggestion s) {
    final was = s._among;
    if (was == null) return alike.length == 1 ? alike.single : null;
    if (alike.length == was.of) return alike[was.nth];
    return alike.where((l) => _apart(l.quad.bounds, was.where) < 2).firstOrNull;
  }

  /// Notes which of the lines that read alike [s] is about.
  void _tellApart(Suggestion s) {
    final m = _models[s.page], where = s.where;
    if (m == null || where == null || s.before == null) return;
    final alike = s.change['target'] == 'paragraph'
        ? _startsOf(m, s)
        : [
            for (final line in m.lines)
              if (line.text == s.before) line,
          ];
    if (alike.isEmpty) return;
    var nth = 0;
    for (var i = 1; i < alike.length; i++) {
      if (_apart(alike[i].quad.bounds, where) <
          _apart(alike[nth].quad.bounds, where)) {
        nth = i;
      }
    }
    s._among = (nth: nth, of: alike.length, where: alike[nth].quad.bounds);
  }

  static double _apart(Box a, Box b) =>
      (a.left - b.left).abs() + (a.top - b.top).abs();

  PageDrawing? _drawingFor(PageModel m, Suggestion s) {
    final where = s.where;
    if (where == null) return null;
    for (final d in m.drawings) {
      final box = d.quad.bounds;
      if ((box.left - where.left).abs() < 1 &&
          (box.top - where.top).abs() < 1 &&
          (box.right - where.right).abs() < 1 &&
          (box.bottom - where.bottom).abs() < 1) {
        return d;
      }
    }
    return null;
  }
}
