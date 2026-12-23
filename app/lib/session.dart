import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import 'engine.dart';

/// What a click on the page does: [read] selects text, follows links and
/// fills in forms; [edit] picks a line or a picture to change.
enum Tool { read, edit }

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
  final int line;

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
      shown = para.text;

  /// Whether what was typed is on the page.
  bool get settled => want == shown;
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

  /// text, remove, move, picture or field.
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
    if (value != null && _typing != null) {
      unawaited(endTyping().catchError((_) => null));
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
      if (want != t.original) {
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
        _notes.add(StepNote('Changed text', page: t.page));
      }
      final m = await _readModel(t.page);
      _models[t.page] = m;
      t.para =
          para ??
          (t.line < m.lines.length ? m.paraOf(m.lines[t.line]) : null) ??
          const PagePara(lines: [], text: '', at: [], len: [], wraps: false);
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
  }) => _step(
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
      switch (s.kind) {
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
        case 'remove' || 'move' || 'picture':
          final drawing = _drawingFor(m, s);
          if (drawing == null) {
            return stale('The picture there has changed since.');
          }
          if (s.kind == 'remove') {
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
