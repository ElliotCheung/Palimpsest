// The assistant connection on Linux and macOS (native/src/agent_socket.cpp),
// for real: this process is the window, and a helper's calls are made from
// a second isolate, as `palimpsest --mcp` makes them from a second process.
@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:test/test.dart';

/// Answers the next request the window receives with [answer], as the app
/// does: wait, poll, reply.
Future<Map<String, dynamic>> serveOne(
  PalimpsestNative native,
  Map<String, dynamic> Function(Map<String, dynamic> message) answer,
) async {
  var seen = 0;
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    final waited = native.agent('wait', {'seen': seen, 'ms': 200});
    seen = waited['arrived'] as int;
    final events = (native.agent('poll')['events'] as List)
        .cast<Map<String, dynamic>>();
    for (final event in events) {
      if (event['kind'] != 'request') continue;
      final message =
          jsonDecode(event['message'] as String) as Map<String, dynamic>;
      native.agent('reply', {'id': event['id'], 'response': answer(message)});
      return event;
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('No request arrived');
}

void main() {
  late PalimpsestNative native;
  late int window;

  setUpAll(() {
    native = PalimpsestNative.load();
    window = native.agent('start')['instance'] as int;
  });
  tearDownAll(() {
    native.agent('disconnect');
    native.agent('stop');
  });

  test('a window says who it is, and what the app told it', () async {
    expect(window, pid);
    native.agent('describe', {
      'window': {
        'document': {'title': 'latex.pdf'},
      },
    });
    final seen = await Isolate.run(
      () => PalimpsestNative.load().agent('windows'),
    );
    final windows = (seen['windows'] as List).cast<Map<String, dynamic>>();
    final mine = windows.singleWhere((w) => w['id'] == window);
    expect(mine['app'], 'palimpsest');
    expect(mine['responsive'], isTrue);
    expect(mine['holder'], isNull);
    expect((mine['window'] as Map)['document'], {'title': 'latex.pdf'});
    expect(mine['exe'], isNotEmpty);
    expect((seen['self'] as Map)['pid'], pid);
  });

  test('a request reaches the window and its answer comes back', () async {
    final asked = Isolate.run(
      () => PalimpsestNative.load().agent('exchange', {
        'instance': pid,
        'message': {'tool': 'palimpsest_status', 'n': 1},
      }),
    );
    final event = await serveOne(
      native,
      (message) => {'ok': true, 'echo': message['n'], 'text': 'reçu ✓'},
    );
    expect(event['pid'], pid);
    final result = await asked;
    expect(result['failed'], isNull);
    expect(result['fresh'], isTrue);
    expect(result['instance'], window);
    expect(result['response'], {'ok': true, 'echo': 1, 'text': 'reçu ✓'});

    // The same connection carries the next one.
    final again = Isolate.run(
      () => PalimpsestNative.load().agent('exchange', {
        'instance': pid,
        'message': {'n': 2},
      }),
    );
    await serveOne(native, (message) => {'echo': message['n']});
    final second = await again;
    expect(second['fresh'], isFalse);
    expect(second['response'], {'echo': 2});

    // While it is held, the window says by whom, and a second helper is
    // told it is busy.
    final seen = native.agent('windows');
    final mine = (seen['windows'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((w) => w['id'] == window);
    expect((mine['holder'] as Map)['helper'], pid);
    final folder =
        Platform.environment['PALIMPSEST_RUNTIME_DIR'] ??
        (Platform.isLinux && Platform.environment['XDG_RUNTIME_DIR'] != null
            ? '${Platform.environment['XDG_RUNTIME_DIR']}/palimpsest'
            : null);
    final sockets = [
      ?folder,
      '/tmp/palimpsest-${_uid()}',
      '${Directory.systemTemp.path}/palimpsest',
    ].map((dir) => '$dir/agent-$pid.sock').where((f) => File(f).existsSync());
    final other = await Socket.connect(
      InternetAddress(sockets.first, type: InternetAddressType.unix),
      0,
    );
    final greeting = await other.first.timeout(const Duration(seconds: 5));
    expect(String.fromCharCodes(greeting), 'B');
    other.destroy();
  });

  test('a helper that leaves frees the connection', () async {
    native.agent('disconnect');
    var seen = 0;
    var left = false;
    for (var i = 0; i < 50 && !left; i++) {
      seen = native.agent('wait', {'seen': seen, 'ms': 100})['arrived'] as int;
      left = (native.agent('poll')['events'] as List).any(
        (e) => (e as Map)['kind'] == 'disconnected',
      );
    }
    expect(left, isTrue);
    final mine = (native.agent('windows')['windows'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((w) => w['id'] == window);
    expect(mine['holder'], isNull);
  });

  test('a request to a window that is not there fails as "gone"', () {
    native.agent('disconnect');
    final result = native.agent('exchange', {
      'instance': 999999999,
      'message': {'n': 3},
    });
    expect((result['failed'] as Map)['reason'], 'gone');
    expect((result['failed'] as Map)['delivered'], 'no');
  });
}

int _uid() =>
    int.parse((Process.runSync('id', ['-u']).stdout as String).trim());
