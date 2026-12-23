/// The `palimpsest.exe --mcp` helper's side of the connection: it finds the open
/// Palimpsest windows (each answers a small pipe with who it is: document, build,
/// Windows session, which helper holds it), attaches to the one the
/// assistant chose, follows it when Palimpsest restarts, and lets go of it when
/// the assistant has been idle. Nothing here lists processes or reads
/// command lines, and the pairing key never appears in what it reports.
///
/// Requests are never replayed blindly: one is sent again only when the
/// transport proves the window never received it, or when it reads without
/// changing anything. A change is sent with the document it was meant for, and
/// the window refuses it if another document is open now.
library;

import 'dart:async';

import 'contract.dart';

/// One call into the native transport (native/agent_pipe.cpp):
/// `windows`, `exchange` or `disconnect`.
typedef AgentNativeCall =
    Future<Map<String, dynamic>> Function(
      String call,
      Map<String, dynamic> request,
    );

class AgentLink {
  final AgentNativeCall native;

  /// The pairing key from the setup command, sent with every request and
  /// never reported.
  final String? key;

  /// `--instance`: a window chosen by process id (diagnostics and tests).
  final int? pinned;

  /// After this long without a call from the assistant, the helper lets go
  /// of the window, so a forgotten session does not keep it from others.
  /// The next call attaches again.
  final Duration idleAfter;

  /// How long to wait for Palimpsest to come back after its window closed.
  final Duration followFor;
  final Future<void> Function(Duration) pause;

  AgentLink(
    this.native, {
    this.key,
    this.pinned,
    this.idleAfter = const Duration(minutes: 20),
    this.followFor = const Duration(seconds: 12),
    Future<void> Function(Duration)? pause,
  }) : pause = pause ?? Future<void>.delayed;

  Map<String, dynamic>? _self;
  Map<String, dynamic>? _window;
  bool _open = false;

  /// The assistant's palimpsest_connect arguments, replayed to attach again.
  Map<String, dynamic>? _connect;

  /// The document the assistant last saw ([_seen] once it has seen one).
  String? _document, _documentTitle;
  bool _seen = false;

  final _notices = <String>[];
  Timer? _idle;
  int _busy = 0;

  /// The window this helper is attached to, as the assistant sees it.
  Map<String, dynamic>? get window =>
      _window == null ? null : _summary(_window!);
  bool get open => _open;

  void close() {
    _idle?.cancel();
    _idle = null;
  }

  /// One tool call. [background]: the helper's own resource check, which
  /// neither keeps the connection alive nor reopens it.
  Future<Map<String, dynamic>> call(
    String tool,
    Map<String, dynamic> arguments, {
    bool background = false,
  }) async {
    if (tool == 'palimpsest_windows') return _windowsTool();
    if (background) {
      if (!_open || _window == null) throw StateError('Not connected.');
      final outcome = await _once(tool, arguments);
      if (outcome.failed != null) {
        throw StateError(outcome.failed!['error'] as String? ?? 'Failed.');
      }
      return _result(tool, outcome.response!, background: true);
    }
    _busy++;
    try {
      return await _foreground(tool, arguments);
    } finally {
      _busy--;
      _touch();
    }
  }

  Future<Map<String, dynamic>> _foreground(
    String tool,
    Map<String, dynamic> arguments,
  ) async {
    if (tool == 'palimpsest_connect') return _connectTool(arguments);
    if (_connect == null || _window == null) {
      throw StateError(
        'Not connected: call palimpsest_connect first. palimpsest_windows lists the open Palimpsest windows.',
      );
    }
    if (!_open) await _attachAgain();
    final changes = agentToolChanges(tool);
    var outcome = await _once(tool, arguments);
    if (outcome.failed case final failed?) {
      final reason = failed['reason'];
      // The window closed before it got the request (Palimpsest restarted), or a
      // read was cut off: anything the window never received, and any read,
      // is safe to send again once. A change that may have arrived is not.
      if (reason == 'gone') {
        await _follow();
        outcome = await _once(tool, arguments);
      } else if (reason == 'ended' && !changes) {
        await _attachAgain();
        outcome = await _once(tool, arguments);
      }
      if (outcome.failed case final again?) {
        throw StateError(_withNotices(again['error'] as String));
      }
    }
    return _result(tool, outcome.response!);
  }

  // -----------------------------------------------------------------
  // Windows.

  Future<List<Map<String, dynamic>>> _windows() async {
    final result = await native('windows', const {});
    _self = (result['self'] as Map?)?.cast<String, dynamic>();
    return [
      for (final w in result['windows'] as List? ?? const [])
        (w as Map).cast<String, dynamic>(),
    ];
  }

  static bool _sameExe(Object? a, Object? b) =>
      a is String && b is String && a.toLowerCase() == b.toLowerCase();

  static String? _title(Map<String, dynamic> w) =>
      ((w['window'] as Map?)?['document'] as Map?)?['title'] as String?;
  static String? _folder(Map<String, dynamic> w) =>
      ((w['window'] as Map?)?['document'] as Map?)?['folder'] as String?;

  /// Windows matching [selector]: a window id, or part of a document title or
  /// folder. Without one, the windows of [exe] (this helper's own build).
  ({List<Map<String, dynamic>> all, List<Map<String, dynamic>> pool}) _match(
    List<Map<String, dynamic>> all,
    String? selector, {
    Object? exe,
  }) {
    final text = selector?.trim().toLowerCase();
    if (text != null && text.isNotEmpty) {
      final id = int.tryParse(text);
      return (
        all: all,
        pool: [
          for (final w in all)
            if (id != null
                ? w['id'] == id
                : (_title(w)?.toLowerCase().contains(text) ?? false) ||
                      (_folder(w)?.toLowerCase().contains(text) ?? false))
              w,
        ],
      );
    }
    final build = exe ?? _self?['exe'];
    return (
      all: all,
      pool: [
        for (final w in all)
          if (_sameExe(w['exe'], build)) w,
      ],
    );
  }

  Map<String, dynamic> _summary(Map<String, dynamic> w) {
    final described = (w['window'] as Map?)?.cast<String, dynamic>() ?? {};
    final holder = (w['holder'] as Map?)?.cast<String, dynamic>();
    final assistant = (described['assistant'] as Map?)?.cast<String, dynamic>();
    final document = (described['document'] as Map?)?.cast<String, dynamic>();
    return {
      'id': w['id'],
      'document': document?['title'],
      'folder': ?document?['folder'],
      'build': w['build'],
      'exe': w['exe'],
      'session': w['session'],
      'started': w['started'],
      if (w['responsive'] == false) 'responding': false,
      'assistant': holder == null
          ? null
          : {
              'name': ?assistant?['name'],
              'state': ?assistant?['state'],
              'helper': holder['helper'],
              'yours': holder['helper'] == _self?['pid'],
              'since': ?holder['since'],
              'lastRequest': ?_nonEmpty(holder['lastRequest']),
            },
      if (_window != null && _window!['id'] == w['id']) 'attached': _open,
    };
  }

  static Object? _nonEmpty(Object? v) => v == '' ? null : v;

  Map<String, dynamic> _you() => {
    'helper': _self?['pid'],
    'session': _self?['session'],
    'build': _self?['build'],
    'exe': _self?['exe'],
    'host': _self?['host'],
  };

  Future<Map<String, dynamic>> _windowsTool() async {
    final all = await _windows();
    return {
      'you': _you(),
      'windows': [for (final w in all) _summary(w)],
      'notice': all.isEmpty
          ? 'No Palimpsest window is open, or assistant connections are off in Settings > Assistants.'
          : 'Pass a window id or part of a document title to palimpsest_connect as window to choose one. '
                'A window held by another helper is not yours to free: ask the person, and never end Palimpsest processes yourself.',
    };
  }

  Map<String, dynamic> _choose(
    List<Map<String, dynamic>> all,
    List<Map<String, dynamic>> pool,
    String? selector,
  ) {
    final String notice;
    if (all.isEmpty) {
      throw StateError(
        'Palimpsest is not open, or assistant connections are off in Palimpsest\'s Settings > Assistants.',
      );
    } else if (selector != null && pool.isEmpty) {
      notice = 'No open Palimpsest window matches "$selector".';
    } else if (pool.isEmpty) {
      notice =
          'No Palimpsest window of this build (${_self?['build'] ?? 'this copy'}) is open; '
          'the open ones are other builds. Choose one only if the person wants that build.';
    } else {
      notice = 'Several Palimpsest windows are open.';
    }
    return {
      'status': 'choose_window',
      'notice':
          '$notice Call palimpsest_connect again with window set to the id or part of the document title of the one to use, or ask the person which.',
      'windows': [for (final w in pool.isEmpty ? all : pool) _summary(w)],
    };
  }

  // -----------------------------------------------------------------
  // Attaching.

  Future<Map<String, dynamic>> _connectTool(
    Map<String, dynamic> arguments,
  ) async {
    final selector = arguments['window'] as String?;
    final forward = {...arguments}..remove('window');
    final all = await _windows();
    Map<String, dynamic> target;
    if (selector == null && pinned != null) {
      target =
          all.where((w) => w['id'] == pinned).firstOrNull ?? {'id': pinned};
    } else if (selector == null &&
        _window != null &&
        all.any((w) => w['id'] == _window!['id'])) {
      // Already attached (or attaching): ask the same window again.
      target = all.firstWhere((w) => w['id'] == _window!['id']);
    } else {
      final m = _match(all, selector);
      if (m.pool.length != 1) return _choose(m.all, m.pool, selector);
      target = m.pool.single;
    }
    if (_window != null && _window!['id'] != target['id']) {
      await _letGo();
      _seen = false;
    }
    _window = target;
    final outcome = await _once('palimpsest_connect', forward);
    if (outcome.failed case final failed?) {
      throw StateError(_withNotices(failed['error'] as String));
    }
    final result = _result('palimpsest_connect', outcome.response!);
    _connect = forward;
    return {...result, 'window': _summary(target)};
  }

  /// Attaches to the same window again, after the helper let go of it.
  Future<void> _attachAgain() async {
    final outcome = await _once('palimpsest_connect', _connect!);
    if (outcome.failed case final failed?) {
      if (failed['reason'] == 'gone') return _follow();
      throw StateError(_withNotices(failed['error'] as String));
    }
    _attached(outcome.response!, again: true);
  }

  /// The window closed: find the one Palimpsest opened in its place (the same
  /// build), attach to it and say so.
  Future<void> _follow() async {
    final old = _window!;
    _open = false;
    final end = DateTime.now().add(followFor);
    while (true) {
      final all = await _windows();
      final fresh = [
        for (final w in _match(all, null, exe: old['exe']).pool)
          if (w['id'] != old['id']) w,
      ];
      if (fresh.length > 1) {
        throw StateError(
          _withNotices(
            'The Palimpsest window ${old['id']} closed, and several Palimpsest windows are open now: '
            '${fresh.map(_describe).join('; ')}. Nothing was sent. '
            'Call palimpsest_connect with window set to the id or document title of the one to use.',
          ),
        );
      }
      if (fresh.length == 1) {
        _window = fresh.single;
        break;
      }
      if (DateTime.now().isAfter(end)) {
        throw StateError(
          _withNotices(
            'The Palimpsest window ${old['id']}${_documentTitle == null ? '' : ' ("$_documentTitle")'} closed and no other opened. '
            'Nothing was sent. palimpsest_windows lists what is open; ask the person before choosing another build.',
          ),
        );
      }
      await pause(const Duration(milliseconds: 500));
    }
    final outcome = await _once('palimpsest_connect', _connect!);
    if (outcome.failed case final failed?) {
      throw StateError(_withNotices(failed['error'] as String));
    }
    _notices.add(
      'Palimpsest restarted: now connected to window ${_describe(_window!)}.',
    );
    _attached(outcome.response!, again: true);
  }

  void _attached(Map<String, dynamic> response, {required bool again}) {
    if (response['ok'] != true) {
      throw StateError(_withNotices('${response['error'] ?? 'Refused.'}'));
    }
    final result = (response['result'] as Map).cast<String, dynamic>();
    if (result['status'] == 'awaiting_approval') {
      _notices.add(
        'The person has to allow you again in that window; call palimpsest_wait to learn when.',
      );
    }
    // A replayed connect does not show the assistant the document, so it does
    // not change which document its changes are meant for.
    if (!again) _see(response['window']);
  }

  String _describe(Map<String, dynamic> w) {
    final title = _title(w);
    return '${w['id']} (${w['build'] ?? '?'} build, ${title == null ? 'no document open' : 'document "$title"'})';
  }

  Future<void> _letGo() async {
    if (!_open) return;
    _open = false;
    try {
      await native('disconnect', const {});
    } catch (_) {
      // Closing; nothing is retried.
    }
  }

  void _touch() {
    _idle?.cancel();
    _idle = Timer(idleAfter, () {
      if (_busy > 0) return _touch();
      _letGo();
    });
  }

  // -----------------------------------------------------------------
  // Requests.

  Future<({Map<String, dynamic>? response, Map<String, dynamic>? failed})>
  _once(String tool, Map<String, dynamic> arguments) async {
    final message = {
      'tool': tool,
      'arguments': arguments,
      'key': ?key,
      if (_seen && agentToolChanges(tool)) 'document': _document,
    };
    final result = await native('exchange', {
      'instance': _window!['id'],
      'message': message,
    });
    if (result['failed'] case final Map failed) {
      _open = false;
      return (response: null, failed: failed.cast<String, dynamic>());
    }
    _open = true;
    return (
      response: (result['response'] as Map).cast<String, dynamic>(),
      failed: null,
    );
  }

  void _see(Object? meta) {
    if (meta is! Map) return;
    final document = (meta['document'] as Map?)?.cast<String, dynamic>();
    final id = document?['id'] as String?,
        title = document?['title'] as String?;
    if (_seen && id != _document) {
      _notices.add(
        id == null
            ? 'No document is open in Palimpsest now${_documentTitle == null ? '' : ' (it had "$_documentTitle")'}.'
            : 'Palimpsest now has "$title" open${_documentTitle == null ? '' : ', not "$_documentTitle"'}.',
      );
    }
    _seen = true;
    _document = id;
    _documentTitle = title;
  }

  /// The window's answer as the tool's result, or its refusal as an error;
  /// news about the connection rides along.
  Map<String, dynamic> _result(
    String tool,
    Map<String, dynamic> response, {
    bool background = false,
  }) {
    if (background) {
      if (response['ok'] != true) throw StateError('${response['error']}');
      return (response['result'] as Map).cast<String, dynamic>();
    }
    _see(response['window']);
    if (response['ok'] != true) {
      throw StateError(
        _withNotices('${response['error'] ?? 'Request failed.'}'),
      );
    }
    final result = (response['result'] as Map).cast<String, dynamic>();
    return {
      ...result,
      if (tool == 'palimpsest_status')
        'connection': {
          'window': ?(_window == null ? null : _summary(_window!)),
          'you': _you(),
        },
      if (_notices.isNotEmpty) 'notice': _takeNotices(result['notice']),
    };
  }

  String _takeNotices([Object? existing]) {
    final text = [if (existing is String) existing, ..._notices].join(' ');
    _notices.clear();
    return text;
  }

  String _withNotices(String message) =>
      _notices.isEmpty ? message : '$message ${_takeNotices()}';
}
