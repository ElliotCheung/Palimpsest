import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import 'engine.dart';

/// What a click on the page does: [read] selects text, follows links and
/// fills in forms; [edit] puts a caret in the text to type there; [move]
/// picks a paragraph or a picture up, to drag it to another place.
enum Tool { read, edit, move }

/// The author of a change the person made themselves.
const you = 'you';

/// One step taken on the document, as the window words it.
class StepNote {
  /// What was done: "Changed text".
  final String what;

  /// [you], or the name of the assistant that suggested it.
  final String by;
  final int? page;
  const StepNote(this.what, {this.by = you, this.page});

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

/// Lines of text picked together, to be moved or removed: a paragraph, or
/// one line of it.
class PickedBlock extends Picked {
  @override
  final int page;
  final List<PageLine> lines;

  /// The line that was clicked: the one that stays picked when the
  /// paragraph is narrowed to a line.
  final PageLine at;
  PickedBlock(this.page, this.lines, this.at);

  bool get whole => lines.length > 1;

  /// The upright box around all of it.
  Box get box {
    var b = lines.first.quad.bounds;
    for (final l in lines.skip(1)) {
      final o = l.quad.bounds;
      b = Box(
        o.left < b.left ? o.left : b.left,
        o.top < b.top ? o.top : b.top,
        o.right > b.right ? o.right : b.right,
        o.bottom > b.bottom ? o.bottom : b.bottom,
      );
    }
    return b;
  }
}

/// Something chosen to be put on a page, which waits for the click that
/// says where.
sealed class Placing {
  const Placing();
}

/// New text: a click starts it there, a drag gives it a width to wrap to.
class PlacingText extends Placing {
  const PlacingText();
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
  PickedText(this.page, this.quads, this.text);
}

/// Text being typed into a paragraph, where it stands on the page. The page
/// follows every keystroke; all of it is one step when the typing ends.
class Typing {
  final int page;

  /// A line of the paragraph, as the page numbered its lines when the
  /// typing began: every keystroke starts again from the page as it was.
  int line;

  /// Set when the text is new on the page ([DocSession.putText]): every
  /// keystroke puts all of it there again.
  final NewText? fresh;

  /// What is selected of the text, for the font controls: places in [want].
  int from = 0, to = 0;

  /// Whether the keys may go elsewhere for a moment (to the font controls
  /// under the page) without the typing ending.
  bool held = false;

  /// Set when the keys should come back to the page (the font was set):
  /// the page takes them, and clears this.
  bool refocus = false;

  /// Whether the page has to be set again though the text is the same (the
  /// font of new text changed).
  bool stale = false;

  /// The paragraph's text when the typing began.
  final String original;

  /// What has been typed so far, and what the page shows of it.
  String want;
  String shown;

  /// The paragraph as the page has it now.
  PagePara para;

  /// Whether the page differs from what it was (a step stands for it).
  bool live = false;

  /// Why the page could not follow what was typed, when it could not.
  String? trouble;

  /// What the person should know about how it was set: a font that stands
  /// in, a paragraph that grew.
  String? note;

  Typing(this.page, this.line, this.para)
    : original = para.text,
      want = para.text,
      shown = para.text,
      fresh = null;

  Typing.fresh(this.page, NewText this.fresh)
    : line = -1,
      original = '',
      want = '',
      shown = '',
      para = const PagePara(lines: [], text: '', at: [], len: [], wraps: false);

  /// Whether what was typed is on the page.
  bool get settled => want == shown && !stale;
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

  /// text, paragraph, font, add, place, remove, move, resize, picture or
  /// field.
  final String kind;

  /// What it would do, in a line: "Change “teh” to “the”".
  final String summary;

  /// The line as it reads now and as it would read (text), or the value a
  /// field would get.
  final String? before, after;

  /// Where on the page it is, as it was when suggested.
  final Box? where;

  /// Why, in the assistant's words.
  final String? reason;

  /// What the engine is asked to do once accepted.
  final Json change;

  SuggestionState state = SuggestionState.waiting;

  /// Why it could not be made, when it could not.
  String? note;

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

  DocSession._(this.engine, this._info);

  /// Opens [path]. A file that needs a password comes back [locked]; call
  /// [unlock] with what the person types.
  static Future<DocSession> open(Engine engine, String path) async {
    final info = DocInfo.fromJson(await engine.call('open', {'path': path}));
    final session = DocSession._(engine, info);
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
    busy.dispose();
    // The engine lets go of the file; nothing waits for it.
    unawaited(
      engine.call('close', {'doc': doc}).catchError((_) => <String, dynamic>{}),
    );
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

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
      try {
        done.complete(await work());
      } catch (e, stack) {
        done.completeError(e, stack);
      }
    });
    return done.future;
  }

  /// What is being done to the file that takes a while: "Saving".
  final busy = ValueNotifier<String?>(null);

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

  /// Reads [page]'s form fields and links, once, for the viewer.
  Future<void> extras(int page) {
    if (_fields.containsKey(page) && _links.containsKey(page)) {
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

  /// The document's own table of contents; empty when it has none.
  List<OutlineItem>? get outlineNow => _outline;
  Future<List<OutlineItem>> outline() async {
    final have = _outline;
    if (have != null) return have;
    return _serial(() async {
      final items = [
        for (final o
            in (await engine.call('outline', {'doc': doc}))['outline'] as List)
          OutlineItem.fromJson(o as Json),
      ];
      _outline = items;
      _changed();
      return items;
    });
  }

  void _touched(int page) {
    _models.remove(page);
    _fields.remove(page);
    _stamps[page] = (_stamps[page] ?? 0) + 1;
  }

  void _touchedAll() {
    _models.clear();
    _fields.clear();
    _links.clear();
    _allStamp++;
  }

  // -------------------------------------------------------------------
  // The window's place in the document.

  Tool _tool = Tool.read;
  Tool get tool => _tool;
  set tool(Tool value) {
    if (value == _tool) return;
    _tool = value;
    _picked = null;
    _letGo();
    if (_typing != null) unawaited(endTyping().catchError((_) => null));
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

  /// Where the viewer is asked to go; it listens.
  final jump = ValueNotifier<Jump?>(null);

  void goTo(int page, {double? y}) {
    if (page < 0 || page >= pageCount) return;
    jump.value = Jump(page, y);
    this.page = page;
  }

  Picked? _picked;
  Picked? get picked => _picked;

  void pick(Picked? value) {
    _picked = value;
    _letGo();
    if (value != null && _typing != null) {
      unawaited(endTyping().catchError((_) => null));
    }
    _changed();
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
      _picked = null;
      if (_typing != null) unawaited(endTyping().catchError((_) => null));
    }
    _changed();
  }

  // -------------------------------------------------------------------
  // Typing into a paragraph.

  Typing? _typing;

  /// The paragraph being typed in, if one is.
  Typing? get typing => _typing;

  /// Starts typing in the paragraph [line] of [page] is in. What was being
  /// typed elsewhere is kept first.
  Future<Typing?> startTyping(int page, PageLine line) async {
    await endTyping();
    _mayChange();
    final m = await model(page);
    if (_disposed || line.line >= m.lines.length) return null;
    final para =
        m.paraOf(m.lines[line.line]) ??
        PagePara(
          lines: [line.line],
          text: line.text,
          at: const [0],
          len: [line.text.length],
          wraps: false,
        );
    _picked = null;
    _typing = Typing(page, para.lines.first, para);
    _changed();
    return _typing;
  }

  /// Starts new text on [page] with its top left corner at ([x], [y]); with
  /// a [width] its words are set to it. Nothing is on the page until
  /// something is typed.
  Future<Typing?> putText(int page, double x, double y, {double? width}) async {
    await endTyping();
    _mayChange();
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
    _typing = Typing.fresh(page, NewText(x, y, width: width, size: size));
    _changed();
    return _typing;
  }

  /// The paragraph now reads [text]: the page follows, a moment later.
  void type(String text) {
    final t = _typing;
    if (t == null || t.want == text) return;
    t.want = text;
    unawaited(_follow(t).catchError((_) {}));
  }

  bool _following = false;

  /// Brings the page up to what was typed. Keystrokes that arrive while the
  /// engine works are taken together.
  Future<void> _follow(Typing t) async {
    if (_following) return;
    _following = true;
    try {
      await _serial(() async {
        while (!t.settled && !_disposed) {
          await _retype(t);
          _changed();
        }
      });
    } finally {
      _following = false;
    }
  }

  /// Sets the paragraph to what was typed, from the page as it was when the
  /// typing began: the step taken for the keystrokes before goes first.
  Future<void> _retype(Typing t) async {
    final want = t.want;
    final args = {'doc': doc};
    PagePara? para;
    try {
      if (t.live) {
        await engine.call('undo', args);
        t.live = false;
      }
      t.note = null;
      t.stale = false;
      if (t.fresh case final fresh?) {
        if (want.trim().isNotEmpty) {
          final r = await engine.call('insertText', {
            'doc': doc,
            'page': t.page,
            'x': fresh.x,
            'y': fresh.y,
            'text': want,
            'size': fresh.size,
            'width': ?fresh.width,
            'font': ?fresh.font,
            if (fresh.bold) 'bold': true,
            if (fresh.italic) 'italic': true,
          });
          t.live = r['changed'] == true;
          t.line = r['line'] as int? ?? -1;
        }
      } else if (want != t.original) {
        final r = await engine.call('type', {
          'doc': doc,
          'page': t.page,
          'line': t.line,
          'text': want,
        });
        t.live = r['changed'] == true;
        if (r['para'] case final Json p) para = PagePara.fromJson(p);
        if (r['font'] case final Json font) {
          final name = font['name'] as String? ?? 'another font';
          t.note = font['same'] == false
              ? 'Some of it is set in $name: this file\'s own font has no such letters, and no font of the same design is on this computer.'
              : 'The letters this file\'s font lacked come from $name on this computer.';
        }
      }
      t.trouble = null;
    } on EngineError catch (e) {
      t.trouble = e.message;
    } finally {
      _touched(t.page);
      await _refreshHistory();
      final at = _history.position;
      if (t.live) {
        // One step for all of it, whatever was typed before.
        if (_notes.length >= at) _notes.removeRange(at - 1, _notes.length);
        while (_notes.length < at - 1) {
          _notes.add(const StepNote('Changed the file'));
        }
        _notes.add(
          StepNote(
            t.fresh == null ? 'Changed text' : 'Added text',
            page: t.page,
          ),
        );
      }
      final m = await _readModel(t.page);
      _models[t.page] = m;
      final on = t.fresh == null || t.live;
      final line = on && t.line >= 0 && t.line < m.lines.length
          ? m.lines[t.line]
          : null;
      t.para =
          para ??
          (line == null ? null : m.paraOf(line)) ??
          (line == null || t.fresh == null
              ? const PagePara(
                  lines: [],
                  text: '',
                  at: [],
                  len: [],
                  wraps: false,
                )
              : PagePara(
                  lines: [line.line],
                  text: line.text,
                  at: const [0],
                  len: [line.text.length],
                  wraps: false,
                ));
      t.shown = want;
    }
  }

  /// Ends the typing. With [keep] false the paragraph goes back to what it
  /// was. Answers what was typed, to tell the person about it.
  Future<Typing?> endTyping({bool keep = true}) async {
    final t = _typing;
    if (t == null) return null;
    if (!keep) t.want = t.original;
    try {
      await _follow(t);
      // A follow that was already running has to finish too.
      await _serial(() async {});
      if (!t.settled) await _follow(t);
    } finally {
      if (identical(_typing, t)) _typing = null;
      if (_query.isNotEmpty) unawaited(search(_query, go: false));
      _changed();
    }
    return t;
  }

  static List<String>? _families;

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
      await _follow(t);
      t.refocus = true;
      _changed();
      if (t.trouble case final trouble?) throw Refused(trouble);
      return;
    }
    final page = t.page, line = t.line;
    final from = t.from < t.to ? t.from : t.to,
        to = t.from < t.to ? t.to : t.from;
    await endTyping();
    try {
      await _stepNow(
        StepNote('Changed the font', page: page),
        () => engine.call('style', {
          'doc': doc,
          'page': page,
          'line': line,
          if (to > from) ...{'from': from, 'to': to},
          'font': ?font,
          'size': ?size,
          'bold': ?bold,
          'italic': ?italic,
        }),
      );
    } finally {
      // The typing goes on where it was, with the same text selected.
      final m = await model(page);
      if (!_disposed &&
          _typing == null &&
          line < m.lines.length &&
          m.lines[line].editable) {
        final again = await startTyping(page, m.lines[line]);
        if (again != null) {
          final end = again.want.length;
          again
            ..from = from > end ? end : from
            ..to = to > end ? end : to
            ..held = true
            ..refocus = true;
          _changed();
        }
      }
    }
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
  bool get changed => _history.changed;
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

  /// Runs one change on [page] and notes it as a step.
  Future<T> _step<T>(
    StepNote note,
    Future<T> Function() change, {
    bool Function(T result)? made,
    bool keepPicked = true,
  }) async {
    await endTyping();
    return _stepNow(note, change, made: made, keepPicked: keepPicked);
  }

  Future<T> _stepNow<T>(
    StepNote note,
    Future<T> Function() change, {
    bool Function(T result)? made,
    bool keepPicked = true,
  }) => _serial(() async {
    _mayChange();
    final before = _history.position;
    final T result;
    try {
      result = await change();
    } finally {
      if (note.page case final page?) {
        _touched(page);
      } else {
        _touchedAll();
      }
      await _refreshHistory();
    }
    if (_history.position > before && (made?.call(result) ?? true)) {
      if (_notes.length > before) _notes.removeRange(before, _notes.length);
      while (_notes.length < _history.position - 1) {
        _notes.add(const StepNote('Changed the file'));
      }
      _notes.add(note);
    }
    _afterChange(keepPicked: keepPicked);
    return result;
  });

  void _afterChange({bool keepPicked = true}) {
    // What was picked may have moved or gone: it is picked again from the
    // page as it is now.
    final picked = keepPicked ? _picked : null;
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
          if (_picked != null ||
              picked.lines.any((l) => l.line >= m.lines.length)) {
            return;
          }
          _picked = PickedBlock(picked.page, [
            for (final l in picked.lines) m.lines[l.line],
          ], m.lines[picked.at.line]);
          _changed();
        }, onError: (_) {}),
      );
    }
    if (picked is PickedLine) {
      unawaited(
        model(picked.page).then((m) {
          if (_picked == null && picked.line.line < m.lines.length) {
            _picked = PickedLine(picked.page, m.lines[picked.line.line]);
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
    if (_query.isNotEmpty) unawaited(search(_query, go: false));
    _changed();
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
      await engine.call('editLine', {
        'doc': doc,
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
    () => engine.call('remove', {
      'doc': doc,
      'page': page,
      if (lines.isNotEmpty) 'lines': lines,
      if (drawings.isNotEmpty) 'drawings': drawings,
    }),
    keepPicked: false,
  );

  /// Moves lines or drawings of [page] by ([dx], [dy]) points.
  Future<void> move(
    int page, {
    List<int> lines = const [],
    List<int> drawings = const [],
    required double dx,
    required double dy,
    String by = you,
  }) async {
    final had = _picked;
    await _step(
      StepNote(
        drawings.isNotEmpty && lines.isEmpty ? 'Moved a picture' : 'Moved text',
        by: by,
        page: page,
      ),
      () => engine.call('move', {
        'doc': doc,
        'page': page,
        if (lines.isNotEmpty) 'lines': lines,
        if (drawings.isNotEmpty) 'drawings': drawings,
        'dx': dx,
        'dy': dy,
      }),
      // Lines are numbered as they stand on the page, so a moved line may
      // have another number now: it is found again where it went.
      keepPicked: lines.isEmpty,
    );
    if (lines.isEmpty || had == null || had.page != page || _disposed) return;
    final m = await model(page);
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

    if (_picked != null) return;
    if (had is PickedBlock) {
      final now = [for (final l in had.lines) ?moved(l)];
      final at = moved(had.at);
      if (now.length == had.lines.length && at != null) {
        _picked = PickedBlock(page, now, at);
      }
    } else if (had is PickedLine) {
      if (moved(had.line) case final line?) _picked = PickedLine(page, line);
    }
    _changed();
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
      () => engine.call('insertImage', {
        'doc': doc,
        'page': page,
        'path': file,
        'x': x,
        'y': y,
        'width': ?width,
        if (signature) 'as': 'signature',
      }),
      keepPicked: false,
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
      _tool = Tool.move;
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
    () => engine.call('insertText', {
      'doc': doc,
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

  /// The paragraph [line] of [page] is in now reads [text].
  Future<void> setParagraph(
    int page,
    int line,
    String text, {
    String by = you,
  }) => _step<Json>(
    StepNote('Changed text', by: by, page: page),
    () => engine.call('type', {
      'doc': doc,
      'page': page,
      'line': line,
      'text': text,
    }),
    made: (r) => r['changed'] == true,
  );

  /// Sets the paragraph [line] of [page] is in, or the part of it between
  /// [from] and [to], in another font.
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
    () => engine.call('style', {
      'doc': doc,
      'page': page,
      'line': line,
      if (from != null && to != null && to > from) ...{'from': from, 'to': to},
      'font': ?font,
      'size': ?size,
      'bold': ?bold,
      'italic': ?italic,
    }),
  );

  /// Gives drawing [drawing] of [page] a new place and size.
  Future<void> resize(int page, int drawing, Box box, {String by = you}) =>
      _step(
        StepNote('Resized a picture', by: by, page: page),
        () => engine.call('place', {
          'doc': doc,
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
    () => engine.call('replaceImage', {
      'doc': doc,
      'page': page,
      'drawing': drawing,
      'path': file,
    }),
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
    () => engine.call('field', {
      'doc': doc,
      'page': page,
      'widget': widget,
      'value': ?value,
      'on': ?on,
    }),
  );

  Future<StepNote?> undo() => _undoRedo('undo');
  Future<StepNote?> redo() => _undoRedo('redo');

  /// Takes the last step back, or puts it back; answers which step it was.
  Future<StepNote?> _undoRedo(String op) async {
    await endTyping();
    return _undoRedoNow(op);
  }

  Future<StepNote?> _undoRedoNow(String op) => _serial(() async {
    _mayChange();
    final note = op == 'undo' ? lastStep : nextStep;
    final before = _history.position;
    await engine.call(op, {'doc': doc});
    _touchedAll();
    await _refreshHistory();
    _picked = null;
    if (_query.isNotEmpty) unawaited(search(_query, go: false));
    _changed();
    if (_history.position == before) return null;
    return note ?? const StepNote('A change');
  });

  /// Writes the document to its own file, or to [to]. [protect] is `keep`
  /// (as the file was), `none`, or `password` with [password].
  Future<String> save({
    String? to,
    String protect = 'keep',
    String? password,
  }) async {
    await endTyping();
    return _saveNow(to: to, protect: protect, password: password);
  }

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
      await _refreshHistory();
      _changed();
      return r['path'] as String;
    } finally {
      busy.value = null;
    }
  });

  /// Writes a copy to [to] and leaves this window on the file it has, with
  /// whatever is not saved there yet.
  Future<String> saveCopy(String to) async {
    await endTyping();
    return _saveCopyNow(to);
  }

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

  Suggestion? suggestion(String id) {
    for (final s in _suggestions) {
      if (s.id == id) return s;
    }
    return null;
  }

  String nextSuggestionId() => 's${++_suggestionSeq}';

  void addSuggestion(Suggestion suggestion) {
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
    if (!s.waiting) return;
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
          final field = fieldsNow(
            s.page,
          ).where((f) => f.name == s.change['name']).firstOrNull;
          if (field == null) return stale('That field is not there any more.');
          await setField(
            s.page,
            field.widget,
            value: s.change['value'] as String?,
            on: s.change['on'] as bool?,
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

  /// The line [s] was about: the one that still reads as it did, nearest
  /// to where it was.
  PageLine? _lineFor(PageModel m, Suggestion s) {
    PageLine? best;
    var bestDistance = double.infinity;
    for (final line in m.lines) {
      if (line.text != s.before) continue;
      final box = line.quad.bounds;
      final d = s.where == null
          ? 0.0
          : (box.left - s.where!.left).abs() + (box.top - s.where!.top).abs();
      if (d < bestDistance) {
        best = line;
        bestDistance = d;
      }
    }
    return best;
  }

  /// The paragraph [s] was about: the lines of the one that still reads as
  /// it did, nearest to where it was.
  List<PageLine>? _paraFor(PageModel m, Suggestion s) {
    List<PageLine>? best;
    var bestDistance = double.infinity;
    for (final line in m.lines) {
      final para = m.paraOf(line);
      if (para != null &&
          para.lines.isNotEmpty &&
          para.lines.first != line.line) {
        continue; // looked at with its first line
      }
      if ((para?.text ?? line.text) != s.before) continue;
      final lines = [
        if (para != null)
          for (final i in para.lines)
            if (i < m.lines.length) m.lines[i],
      ];
      final box = line.quad.bounds;
      final d = s.where == null
          ? 0.0
          : (box.left - s.where!.left).abs() + (box.top - s.where!.top).abs();
      if (d < bestDistance) {
        best = lines.isEmpty ? [line] : lines;
        bestDistance = d;
      }
    }
    return best;
  }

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
