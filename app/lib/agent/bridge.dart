import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/agent_task.dart';

import '../app_settings.dart';
import '../session.dart';
import 'contract.dart';
import 'doing.dart';
import 'strict_json.dart';
import 'tools.dart';

/// The window's end of the assistant connection (native/agent_pipe.cpp).
abstract class AgentTransport {
  void start();

  /// What the window's discovery pipe reports about the app (the open file,
  /// the assistant's name and state); the transport adds the process,
  /// build, Windows session and which helper holds the connection.
  void describe(Map<String, dynamic> window);
  List<Map<String, dynamic>> poll();
  void reply(int id, Map<String, dynamic> response);
  void stop();
}

/// A transport that says when something arrived, so the bridge polls then
/// and not five times a second all day.
abstract class AgentArrivals {
  /// Calls [arrived] (on this isolate) whenever [AgentTransport.poll] has
  /// something new, from [AgentTransport.start] until [AgentTransport.stop].
  set onArrival(void Function()? arrived);
}

class NativeAgentTransport implements AgentTransport, AgentArrivals {
  final PalimpsestNative native;
  NativeAgentTransport([PalimpsestNative? native])
    : native = native ?? PalimpsestNative.load();

  @override
  void Function()? onArrival;
  ReceivePort? _arrivals;
  Isolate? _watcher;

  @override
  void start() {
    native.agent('start');
    if (_arrivals != null) return;
    // An isolate of its own sleeps in the DLL until a request is queued
    // (palimpsest_agent_wait), and says so here.
    final port = _arrivals = ReceivePort()..listen((_) => onArrival?.call());
    Isolate.spawn(_watch, port.sendPort, debugName: 'assistant requests').then(
      (isolate) {
        if (identical(_arrivals, port)) {
          _watcher = isolate;
        } else {
          isolate.kill(priority: Isolate.immediate);
        }
      },
      // Without it the bridge still asks on its slow timer.
      onError: (Object _) {},
    );
  }

  static void _watch(SendPort arrived) {
    final native = PalimpsestNative.load();
    var seen = 0;
    while (true) {
      final r = native.agent('wait', {'seen': seen, 'ms': 1000});
      if (r['stopped'] == true) return;
      final now = r['arrived'] as int;
      if (now != seen) {
        seen = now;
        arrived.send(null);
      }
    }
  }

  @override
  void describe(Map<String, dynamic> window) =>
      native.agent('describe', {'window': window});

  @override
  List<Map<String, dynamic>> poll() =>
      (native.agent('poll')['events'] as List).cast<Map<String, dynamic>>();

  @override
  void reply(int id, Map<String, dynamic> response) =>
      native.agent('reply', {'id': id, 'response': response});

  @override
  void stop() {
    // Stopping wakes the watcher, which then ends by itself.
    _arrivals?.close();
    _arrivals = null;
    _watcher?.kill(priority: Isolate.immediate);
    _watcher = null;
    native.agent('stop');
  }
}

/// One thing the assistant did, for the person to see.
class AgentActivity {
  final DateTime at;
  final String text;
  final bool failed;

  /// The kind of work, when it was work.
  final AgentTask? task;
  AgentActivity(this.text, {this.failed = false, this.task})
    : at = DateTime.now();
}

enum AgentState { off, listening, waiting, attached }

/// A short, stable id for the file at [path] (case and separators
/// ignored), so a helper can say which file a change was meant for.
String agentDocumentId(String path) {
  var hash = 0xcbf29ce484222325;
  final normal = path.replaceAll('/', r'\').toLowerCase();
  for (final unit in normal.codeUnits) {
    hash ^= unit;
    hash *= 0x100000001b3; // wraps at 64 bits
  }
  return hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
}

/// Lets one assistant host at a time work on the open file. The person
/// allows each host (or sets it up once in Settings); the assistant only
/// reaches the file through [DocTools], so every change it sends is a
/// suggestion the person accepts or dismisses.
class AgentBridge extends ChangeNotifier {
  final AppSettings settings;
  final AgentTransport Function() _transport;
  final Duration tick;

  AgentBridge(
    this.settings, {
    AgentTransport Function()? transport,
    this.tick = const Duration(milliseconds: 200),
    this.heartbeat = const Duration(seconds: 2),
  }) : _transport = transport ?? NativeAgentTransport.new;

  /// How often the bridge looks anyway when the transport says when
  /// something arrived ([AgentArrivals]): often enough for the window to
  /// count as responding (the helper gives it ten seconds), and a net under
  /// a missed signal. [tick] is for a transport that cannot say.
  final Duration heartbeat;

  AgentTransport? _open;
  Timer? _timer;
  String? error;

  int? _client, _candidate, _pid;
  String? _candidateKey;
  bool remembered = false;

  /// The hash of the connected host's pairing key, when it was set up.
  String? connectedKeyHash;
  final _declined = <int>{};

  /// Helper processes the person allowed (or declined) since connections
  /// were last switched on: a helper that let go of an idle connection, or
  /// lost it, attaches again without asking twice.
  final _allowedHelpers = <int, String>{}, _declinedHelpers = <int>{};

  /// The connected (or asking) assistant's name.
  String clientName = '';

  AgentState get state => _open == null
      ? AgentState.off
      : _client != null
      ? AgentState.attached
      : _candidate != null
      ? AgentState.waiting
      : AgentState.listening;

  /// Whether the asking host could be remembered (it sent a pairing key).
  bool get canRemember => _candidateKey != null;

  final activity = <AgentActivity>[];

  String? _described;

  /// The open file as the helper sees it in each answer.
  Map<String, dynamic>? get _documentMeta {
    final s = _session;
    return s == null
        ? null
        : {'id': agentDocumentId(s.path), 'title': s.name, 'folder': s.path};
  }

  /// Tells the discovery pipe what this window holds (only when it changed).
  void _publish() {
    final t = _open;
    if (t == null) return;
    final window = {
      'document': _documentMeta,
      'assistant': switch (state) {
        AgentState.attached => {'name': clientName, 'state': 'connected'},
        AgentState.waiting => {
          'name': clientName,
          'state': 'awaiting_approval',
        },
        _ => null,
      },
    };
    final text = jsonEncode(window);
    if (text == _described) return;
    try {
      t.describe(window);
      _described = text;
    } catch (_) {
      // Discovery shows the window without its file until the next change.
    }
  }

  @override
  void notifyListeners() {
    _publish();
    super.notifyListeners();
  }

  void _log(String text, {bool failed = false, AgentTask? task}) {
    activity.insert(0, AgentActivity(text, failed: failed, task: task));
    if (activity.length > 60) activity.removeLast();
  }

  // -------------------------------------------------------------------
  // The open file.

  DocSession? _session;
  DocSession? get session => _session;
  set session(DocSession? value) {
    if (identical(value, _session)) return;
    _session?.removeListener(_documentChanged);
    _forgetWork();
    _session = value;
    _snapshot();
    value?.addListener(_documentChanged);
    _event({
      'kind': 'document',
      if (value != null) ...{
        'opened': value.name,
        'locked': value.locked,
      } else
        'closed': true,
    });
    _workChanged();
    notifyListeners();
  }

  /// Opens the PDF an assistant named, in the window. Set by the window;
  /// throws [Refused] with the reason when it does not.
  Future<void> Function(String path)? opener;

  /// What the assistant's events compare against.
  var _states = <String, SuggestionState>{};
  int _standing = 0;
  bool _changed = false, _locked = false;

  void _snapshot() {
    final s = _session;
    _states = {
      for (final g in s?.suggestions ?? const <Suggestion>[]) g.id: g.state,
    };
    _standing = s?.stepsStanding ?? 0;
    _changed = s?.changed ?? false;
    _locked = s?.locked ?? false;
    _publish();
  }

  void _documentChanged() {
    final s = _session;
    if (s == null) return;
    final decided = <Map<String, dynamic>>[];
    for (final g in s.suggestions) {
      final before = _states[g.id];
      if (before == null || before == g.state) continue;
      decided.add({
        'suggestion': g.id,
        'page': g.page + 1,
        'now': g.state.name,
        'note': ?g.note,
      });
    }
    if (decided.isNotEmpty) {
      _event({'kind': 'decided', 'suggestions': decided});
    }
    // A step the person took themselves (an accepted suggestion carries its
    // assistant's name), or one they took back.
    final standing = s.stepsStanding;
    final steps = s.steps;
    final own = [
      for (var i = _standing; i < standing && i < steps.length; i++)
        if (steps[i].by == you) steps[i],
    ];
    if (standing < _standing || own.isNotEmpty) {
      _event({
        'kind': 'person-edited',
        'now': standing < _standing ? 'Undid a step' : own.last.words,
        'note': 'Pages may have changed: read them again before suggesting.',
      });
    }
    if (_changed && !s.changed && s.stepsStanding == _standing) {
      _event({'kind': 'saved', 'path': s.path});
    }
    if (_locked && !s.locked) {
      _event({'kind': 'document', 'opened': s.name, 'locked': false});
    }
    _snapshot();
  }

  // -------------------------------------------------------------------
  // What the assistant is on, for the window to say and to mark.

  /// How long after its last call the assistant still shows as at work: it
  /// sends its calls a few seconds apart while it works.
  Duration workLinger = const Duration(seconds: 6);
  Timer? _lingering;

  /// The calls that run now, and the last one that did something.
  final _running = <AgentDoing>[];
  AgentDoing? _last;
  DateTime? _workedAt;
  bool _wasWorking = false;

  /// What the assistant is on, or was on a moment ago ([workLinger]). Null
  /// when it is on nothing: waiting for the person (palimpsest_wait) and
  /// connecting are not work.
  final doing = ValueNotifier<AgentDoing?>(null);

  /// Whether the assistant has work under way.
  bool get working =>
      _client != null &&
      (_running.isNotEmpty ||
          (_workedAt != null &&
              DateTime.now().difference(_workedAt!) < workLinger));

  /// Tells the window what the assistant is on, and when it starts or stops
  /// working (also run by the timer, to see work end).
  void _workChanged() {
    final now = working;
    doing.value = now ? _running.lastOrNull ?? _last : null;
    // Work shows for a little longer than it lasts: looked at again then.
    _lingering?.cancel();
    _lingering = now && _running.isEmpty
        ? Timer(workLinger + const Duration(milliseconds: 20), _workChanged)
        : null;
    if (now == _wasWorking) return;
    _wasWorking = now;
    notifyListeners();
  }

  void _worked(AgentDoing on) {
    _last = on;
    _workedAt = DateTime.now();
  }

  void _forgetWork() {
    _running.clear();
    _last = null;
    _workedAt = null;
  }

  // -------------------------------------------------------------------
  // Events for palimpsest_wait.

  final _events = <(int, Map<String, dynamic>)>[];
  int _seq = 0;
  Completer<void>? _signal;

  void _event(Map<String, dynamic> event) {
    _events.add((++_seq, event));
    if (_events.length > 200) _events.removeAt(0);
    _signal?.complete();
    _signal = null;
  }

  /// [client] waits for something to happen. One the person has not let in
  /// yet hears only of its connection, and nothing of their file.
  Future<Map<String, dynamic>> _wait(
    int client,
    Map<String, dynamic> args,
  ) async {
    final since = args['since'] as int? ?? _seq;
    final timeout = Duration(seconds: args['timeout'] as int? ?? 10);
    final end = DateTime.now().add(timeout);
    while (true) {
      final fresh = [
        for (final (seq, e) in _events)
          if (seq > since && (client == _client || e['kind'] == 'connection'))
            {'seq': seq, ...e},
      ];
      final left = end.difference(DateTime.now());
      if (fresh.isNotEmpty || left <= Duration.zero) {
        final missed =
            _events.isNotEmpty && since < _events.first.$1 - 1 && since > 0;
        return {
          'cursor': _seq,
          'events': fresh,
          'missed': ?(missed ? true : null),
          'connection': state == AgentState.attached
              ? 'connected'
              : 'awaiting_approval',
          'suggestionsWaiting':
              _session?.waiting.where((s) => s.by == clientName).length ?? 0,
        };
      }
      final signal = _signal ??= Completer<void>();
      await signal.future.timeout(left, onTimeout: () {});
    }
  }

  // -------------------------------------------------------------------
  // Connection.

  /// Listens for assistants, if the person allows connections.
  void start() {
    if (_open != null || !settings.assistants) return;
    try {
      final t = _transport();
      t.start();
      _open = t;
      _described = null;
      error = null;
      if (t is AgentArrivals) {
        (t as AgentArrivals).onArrival = pump;
        _timer = Timer.periodic(heartbeat, (_) => pump());
      } else {
        _timer = Timer.periodic(tick, (_) => pump());
      }
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _lingering?.cancel();
    _lingering = null;
    final t = _open;
    _open = null;
    if (t is AgentArrivals) (t as AgentArrivals).onArrival = null;
    if (_client != null) _log('Disconnected.');
    _detach();
    _candidate = null;
    _candidateKey = null;
    _declined.clear();
    _allowedHelpers.clear();
    _declinedHelpers.clear();
    try {
      t?.stop();
    } catch (_) {
      // Closing; nothing to report.
    }
    _signal?.complete();
    _signal = null;
    notifyListeners();
  }

  /// Ends the current assistant's connection and listens again.
  void disconnect() {
    stop();
    start();
  }

  @override
  void dispose() {
    stop();
    _session?.removeListener(_documentChanged);
    doing.dispose();
    super.dispose();
  }

  void _detach() {
    if (_client != null) _event({'kind': 'connection', 'now': 'disconnected'});
    _forgetWork();
    doing.value = null;
    _wasWorking = false;
    _client = null;
    _pid = null;
    remembered = false;
    connectedKeyHash = null;
  }

  /// Lets the asking assistant work on the file; [remember] sets it up so
  /// it attaches without asking next time.
  void allow({bool remember = false}) {
    final candidate = _candidate;
    if (candidate == null) return;
    final key = _candidateKey;
    if (remember && key != null) settings.rememberHost(clientName, key);
    _attach(candidate, remembered: remember && key != null);
    if (remember && key != null) connectedKeyHash = pairingKeyHash(key);
    notifyListeners();
  }

  void decline() {
    final candidate = _candidate;
    if (candidate == null) return;
    _declined.add(candidate);
    if (_pid case final pid?) _declinedHelpers.add(pid);
    _candidate = null;
    _candidateKey = null;
    _log('Declined $clientName.');
    _event({'kind': 'connection', 'now': 'declined'});
    notifyListeners();
  }

  void _attach(int client, {required bool remembered, bool again = false}) {
    _client = client;
    this.remembered = remembered;
    _candidate = null;
    if (_pid case final pid?) _allowedHelpers[pid] = clientName;
    _log(
      again
          ? '$clientName reconnected.'
          : remembered
          ? 'Connected $clientName (set up in Settings).'
          : 'Allowed $clientName for this session.',
    );
    _event({'kind': 'connection', 'now': 'connected'});
  }

  int? get peerProcess => _pid;

  /// Polls the transport and answers requests (also called by tests).
  void pump() {
    final t = _open;
    if (t == null) return;
    _workChanged();
    final List<Map<String, dynamic>> events;
    try {
      events = t.poll();
    } catch (e) {
      error = '$e';
      notifyListeners();
      return;
    }
    for (final event in events) {
      switch (event['kind']) {
        case 'disconnected':
          final client = event['client'] as int?;
          if (client == _client) {
            _log('$clientName disconnected.');
            _detach();
          }
          if (client == _candidate) {
            _candidate = null;
            _candidateKey = null;
          }
          notifyListeners();
        case 'request':
          _answer(t, event);
      }
    }
  }

  Future<void> _answer(AgentTransport t, Map<String, dynamic> event) async {
    final id = event['id'] as int;
    Map<String, dynamic> response;
    try {
      final result = await handle(
        event['client'] as int,
        event['message'] as String,
        pid: event['pid'] as int?,
      );
      response = {'ok': true, 'result': result};
    } catch (e) {
      response = {'ok': false, 'error': _message(e)};
    }
    response['window'] = {'document': _documentMeta};
    if (!identical(t, _open)) return;
    try {
      t.reply(id, response);
    } catch (_) {
      // The assistant gave up waiting; nothing was retried.
    }
  }

  /// One request from client [client]: `{tool, arguments, key?}`.
  Future<Map<String, dynamic>> handle(
    int client,
    String message, {
    int? pid,
  }) async {
    final parsed = decodeStrictJson(message, maxBytes: agentRequestLimit);
    if (parsed is! Map<String, dynamic> ||
        parsed['tool'] is! String ||
        parsed['arguments'] is! Map<String, dynamic> ||
        (parsed['key'] != null && parsed['key'] is! String) ||
        (parsed['document'] != null && parsed['document'] is! String)) {
      throw const FormatException('Invalid request.');
    }
    final tool = parsed['tool'] as String;
    final args = parsed['arguments'] as Map<String, dynamic>;
    final definition = agentTools.where((t) => t['name'] == tool).firstOrNull;
    if (definition == null) throw FormatException('Unknown tool $tool.');
    validateAgentArguments(
      definition['inputSchema'] as Map<String, dynamic>,
      args,
    );
    if (tool == 'palimpsest_windows') {
      throw StateError(
        'palimpsest_windows is answered by the assistant helper.',
      );
    }
    if (tool == 'palimpsest_connect') {
      return _connect(client, args, parsed['key'] as String?, pid);
    }
    if (tool == 'palimpsest_wait' &&
        (client == _client || client == _candidate)) {
      // It stopped to hear from the person: what it did last is over now, and
      // not in a moment. (A look that does not wait is the helper's own.)
      if (client == _client && args['timeout'] != 0 && _running.isEmpty) {
        _forgetWork();
        _workChanged();
      }
      return _wait(client, args);
    }
    if (client != _client) {
      throw StateError(
        _declined.contains(client)
            ? 'The person declined this connection. Do not retry.'
            : 'Not connected: call palimpsest_connect, and wait for the person to allow it.',
      );
    }
    // A change is sent with the file the assistant last saw; another may
    // have opened since (in this window, or after Palimpsest restarted).
    if (parsed.containsKey('document') &&
        agentToolChanges(tool) &&
        tool != 'palimpsest_open' &&
        parsed['document'] != _documentMeta?['id']) {
      final name = _session?.name;
      throw StateError(
        name == null
            ? 'No file is open in Palimpsest now. Nothing was changed.'
            : 'Palimpsest now has "$name" open, not the file this change was meant for. Nothing was changed; read it again with palimpsest_status first.',
      );
    }
    final session = _session;
    final on = AgentDoing.of(
      tool,
      args,
      onScreen: session?.page ?? 0,
      pageCount: session == null || session.locked ? 0 : session.pageCount,
    );
    _running.add(on);
    _workChanged();
    var worked = false;
    try {
      if (tool == 'palimpsest_open') {
        final result = await _openFile(args['path'] as String);
        worked = true;
        return result;
      }
      if (session == null) {
        if (tool == 'palimpsest_status') {
          return {
            'document': null,
            'notice':
                'No file is open in Palimpsest. Ask the person to open one, or open one with palimpsest_open.',
          };
        }
        throw StateError(
          'No file is open in Palimpsest. Ask the person to open one, or open one with palimpsest_open.',
        );
      }
      final tools = DocTools(
        session,
        author: clientName,
        pictures: settings.sharePages,
      );
      final result = await tools.call(tool, args);
      worked = true;
      _record(tool, args, result, on);
      return result;
    } catch (e) {
      if (tool == 'palimpsest_edit' ||
          tool == 'palimpsest_give' ||
          tool == 'palimpsest_save' ||
          tool == 'palimpsest_open') {
        _log('${_title(tool)}: ${_message(e)}', failed: true);
        notifyListeners();
      }
      rethrow;
    } finally {
      // (Forgotten meanwhile: the assistant left, or another file opened.)
      if (_running.remove(on) && worked) _worked(on);
      _workChanged();
    }
  }

  Future<Map<String, dynamic>> _openFile(String path) async {
    final open = opener;
    if (open == null) {
      throw StateError('This window cannot open a file for you now.');
    }
    await open(path);
    final s = _session;
    _log('Opened ${s?.name ?? path} for $clientName.', task: AgentTask.working);
    notifyListeners();
    return {
      'opened': s?.name ?? path,
      if (s?.locked ?? false) ...{
        'locked': true,
        'notice':
            'The file needs a password. The person types it in the window; palimpsest_wait reports kind document when it is open.',
      },
    };
  }

  Map<String, dynamic> _connect(
    int client,
    Map<String, dynamic> args,
    String? key,
    int? pid,
  ) {
    if (_declined.contains(client) ||
        (pid != null &&
            _declinedHelpers.contains(pid) &&
            client != _client &&
            client != _candidate)) {
      _declined.add(client);
      throw StateError(
        'The person declined this connection. Do not retry; they can set you up in Palimpsest under Settings > Assistants.',
      );
    }
    if (client != _client && client != _candidate) {
      if (_client != null || _candidate != null) {
        throw StateError(
          'Another assistant is connected or asking. Ask the person to click Disconnect under Settings > Assistants, then connect again.',
        );
      }
      final known = key == null ? null : settings.hostFor(key);
      final again = pid == null ? null : _allowedHelpers[pid];
      clientName = known?.name ?? again ?? _cleanName(args['client'] as String);
      _pid = pid;
      if (known != null) {
        _attach(client, remembered: true, again: again != null);
        connectedKeyHash = known.keyHash;
      } else if (again != null) {
        // The same helper process the person allowed earlier, back after
        // letting go of an idle connection or losing it.
        _attach(client, remembered: false, again: true);
      } else {
        _candidate = client;
        _candidateKey = key;
        _log('$clientName asks to connect.');
        _event({'kind': 'connection', 'now': 'awaiting_approval'});
      }
      notifyListeners();
    }
    final connected = client == _client;
    return {
      'status': connected ? 'connected' : 'awaiting_approval',
      if (!connected)
        'notice':
            'The person allows or declines you in the Palimpsest window. Call palimpsest_wait to learn which.',
      'document': _session?.name,
      'pictures': settings.sharePages ? 'shared' : 'not shared',
    };
  }

  static String _cleanName(String name) {
    final clean = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
    return clean.isEmpty
        ? 'Assistant'
        : clean.length > 40
        ? clean.substring(0, 40)
        : clean;
  }

  String _title(String tool) => switch (tool) {
    'palimpsest_edit' => 'Suggestion',
    'palimpsest_give' => 'Extract',
    'palimpsest_save' => 'Save a copy',
    'palimpsest_open' => 'Open a file',
    _ => tool,
  };

  static String _n(int n, String one) => '$n ${n == 1 ? one : '${one}s'}';

  /// Notes suggestions, looks at pages and saved copies in the activity
  /// list (reads are not listed one by one).
  void _record(
    String tool,
    Map<String, dynamic> args,
    Map<String, dynamic> result,
    AgentDoing on,
  ) {
    final where = on.inWords == null ? '' : ' on ${on.inWords}';
    switch (tool) {
      case 'palimpsest_edit':
        final results = (result['results'] as List).cast<Map>();
        final made = results.where((r) => r['status'] == 'suggested').length;
        final failed = results.where((r) => r.containsKey('error')).toList();
        _log(
          [
            if (made > 0) 'Suggested ${_n(made, 'change')}$where',
            if (failed.isNotEmpty)
              '${made > 0 ? 'one' : 'A suggestion'} did not fit: ${failed.first['error']}',
          ].join('; ').replaceFirst(RegExp(r'(?<![.!?])$'), '.'),
          failed: failed.isNotEmpty,
          task: AgentTask.writing,
        );
      case 'palimpsest_undo':
        int back(String key) => (result['results'] as List)
            .where(
              (r) => (r as Map)['status'] == 'withdrawn' && r.containsKey(key),
            )
            .length;
        final suggestions = back('suggestion'), findings = back('finding');
        if (suggestions + findings > 0) {
          _log(
            'Took back ${[if (suggestions > 0) _n(suggestions, 'suggestion'), if (findings > 0) _n(findings, 'extract')].join(' and ')}.',
            task: AgentTask.arranging,
          );
        }
      case 'palimpsest_extract':
        final n = result['found'] as int;
        if (n == 0) return;
        _log(
          args['what'] == 'text'
              ? 'Took out the text$where.'
              : 'Found ${_n(n, args['what'] == 'tables' ? 'table' : 'picture')}$where.',
          task: on.task,
        );
      case 'palimpsest_give':
        _log(
          'Gave you “${args['title']}”: ${result['given']}.',
          task: AgentTask.building,
        );
      case 'palimpsest_page':
        _log(
          'Looked at ${args['region'] == null ? '' : 'part of '}${on.inWords ?? 'a page'}.',
          task: AgentTask.looking,
        );
      case 'palimpsest_show':
        _log('Showed you ${result['shown']}.', task: AgentTask.working);
      case 'palimpsest_save':
        _log('Saved a copy: ${result['saved']}.', task: AgentTask.building);
      default:
        return;
    }
    notifyListeners();
  }

  static String _message(Object error) => switch (error) {
    FormatException(:final message) => message,
    StateError(:final message) => message,
    EngineError(:final message) => message,
    Refused(:final message) => message,
    _ => '$error',
  };
}
