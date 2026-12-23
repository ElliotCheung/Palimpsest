import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/link.dart';

const installed =
    r'C:\Users\me\AppData\Local\Programs\Palimpsest\palimpsest.exe';
const dev = r'C:\Users\me\palimpsest\dist\Build-20261213\palimpsest.exe';

/// A pretend Palimpsest window, as the native transport would see it.
class FakeWindow {
  final int id;
  final String exe;
  String? document;
  bool open = true;
  int? holder;

  /// Requests it received: (tool, arguments, document it was meant for).
  final received = <(String, Map, Object?)>[];
  FakeWindow(this.id, {this.exe = installed, this.document});

  String? get documentId => document == null ? null : 'id-$document';

  Map<String, dynamic> beacon() => {
    'id': id,
    'pid': id,
    'exe': exe,
    'build': exe == installed ? 'installed' : 'dev',
    'session': 2,
    'started': '2026-12-13T10:00:00Z',
    'responsive': true,
    'holder': holder == null
        ? null
        : {'helper': holder, 'since': '2026-12-13T10:01:00Z'},
    'window': {
      'document': document == null
          ? null
          : {
              'id': documentId,
              'title': document,
              'folder': 'D:\\Files\\$document',
            },
      'assistant': holder == null
          ? null
          : {'name': 'Claude Code', 'state': 'connected'},
    },
  };

  Map<String, dynamic> answer(Map message) {
    final tool = message['tool'] as String;
    received.add((tool, message['arguments'] as Map, message['document']));
    final meta = {
      'document': document == null
          ? null
          : {'id': documentId, 'title': document},
    };
    if (message.containsKey('document') && message['document'] != documentId) {
      return {'ok': false, 'error': 'another document', 'window': meta};
    }
    return {
      'ok': true,
      'result': switch (tool) {
        'palimpsest_connect' => {'status': 'connected', 'document': document},
        _ => {'tool': tool},
      },
      'window': meta,
    };
  }
}

/// The native transport over [windows]: the helper is process 900.
class FakeNative {
  final windows = <FakeWindow>[];
  int? connected;
  final calls = <String>[];

  /// Makes the next exchange (of [failTool], if set) fail this way, once.
  Map<String, dynamic>? failNext;
  String? failTool;

  Future<Map<String, dynamic>> call(
    String call,
    Map<String, dynamic> request,
  ) async {
    calls.add(call);
    switch (call) {
      case 'windows':
        return {
          'windows': [
            for (final w in windows)
              if (w.open) w.beacon(),
          ],
          'self': {
            'pid': 900,
            'session': 0,
            'exe': installed,
            'build': 'installed',
            'host': {'pid': 800, 'name': 'claude.exe'},
          },
        };
      case 'disconnect':
        windows.where((w) => w.id == connected).firstOrNull?.holder = null;
        connected = null;
        return {};
      case 'exchange':
        final id = request['instance'] as int;
        final window = windows.where((w) => w.id == id && w.open).firstOrNull;
        final tool = (request['message'] as Map)['tool'];
        if (failNext case final failed?
            when failTool == null || failTool == tool) {
          failNext = null;
          connected = null;
          return {'failed': failed};
        }
        if (window == null) {
          connected = null;
          return {
            'failed': {'reason': 'gone', 'delivered': 'no', 'error': 'closed'},
          };
        }
        connected = id;
        window.holder = 900;
        return {
          'response': window.answer(request['message'] as Map),
          'fresh': false,
        };
    }
    throw StateError(call);
  }
}

AgentLink link(FakeNative native, {Duration? idle}) => AgentLink(
  native.call,
  key: 'k' * 40,
  idleAfter: idle ?? const Duration(minutes: 20),
  followFor: const Duration(milliseconds: 200),
  pause: (_) async {},
);

const edit = {
  'edits': [
    {
      'op': 'hide',
      'args': {'block': 'p1.1', 'reason': 'x'},
    },
  ],
};

void main() {
  test('one window of this build: connect joins it and says which', () async {
    final native = FakeNative()
      ..windows.addAll([
        FakeWindow(10, document: '音乐笔记'),
        FakeWindow(11, exe: dev, document: 'Dev document'),
      ]);
    final l = link(native);
    addTearDown(l.close);
    final result = await l.call('palimpsest_connect', {
      'client': 'Claude Code',
    });
    expect(result['status'], 'connected');
    expect((result['window'] as Map)['id'], 10);
    expect((result['window'] as Map)['document'], '音乐笔记');
    // The window never sees the selector, and the key is never reported.
    expect(native.windows.first.received.single.$2, {'client': 'Claude Code'});
    expect('$result', isNot(contains('k' * 40)));
  });

  test(
    'several windows: no refusal, a list to choose from, then by title',
    () async {
      final native = FakeNative()
        ..windows.addAll([
          FakeWindow(10, document: '旧书'),
          FakeWindow(12, document: '新书'),
        ]);
      final l = link(native);
      addTearDown(l.close);
      final ask = await l.call('palimpsest_connect', {'client': 'Claude Code'});
      expect(ask['status'], 'choose_window');
      expect((ask['windows'] as List).map((w) => w['document']), ['旧书', '新书']);
      expect(native.calls, isNot(contains('exchange')));
      final chosen = await l.call('palimpsest_connect', {
        'client': 'Claude Code',
        'window': '新书',
      });
      expect((chosen['window'] as Map)['id'], 12);
      final byId = await l.call('palimpsest_connect', {
        'client': 'Claude Code',
        'window': '10',
      });
      expect((byId['window'] as Map)['id'], 10);
    },
  );

  test('a development build is not joined by the installed helper', () async {
    final native = FakeNative()..windows.add(FakeWindow(11, exe: dev));
    final l = link(native);
    addTearDown(l.close);
    final ask = await l.call('palimpsest_connect', {'client': 'Claude Code'});
    expect(ask['status'], 'choose_window');
    expect(ask['notice'], contains('other builds'));
    final chosen = await l.call('palimpsest_connect', {
      'client': 'Claude Code',
      'window': '11',
    });
    expect(chosen['status'], 'connected');
  });

  test('palimpsest_windows: who holds each window, and who you are', () async {
    final native = FakeNative()
      ..windows.addAll([
        FakeWindow(10, document: 'A'),
        FakeWindow(12, document: 'B'),
      ]);
    native.windows[1].holder = 555;
    final l = link(native);
    addTearDown(l.close);
    final list = await l.call('palimpsest_windows', {});
    expect((list['you'] as Map)['helper'], 900);
    expect(((list['you'] as Map)['host'] as Map)['name'], 'claude.exe');
    final windows = (list['windows'] as List).cast<Map>();
    expect(windows[0]['assistant'], isNull);
    expect((windows[1]['assistant'] as Map)['helper'], 555);
    expect((windows[1]['assistant'] as Map)['yours'], isFalse);
    expect(native.calls, ['windows']);
  });

  test(
    'Palimpsest restarts with the same document: the call goes through, with a notice',
    () async {
      final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
      final l = link(native);
      addTearDown(l.close);
      await l.call('palimpsest_connect', {'client': 'Claude Code'});
      native.windows.first.open = false;
      native.windows.add(FakeWindow(20, document: 'A'));
      final edited = await l.call('palimpsest_edit', edit);
      expect(edited['tool'], 'palimpsest_edit');
      expect(edited['notice'], contains('now connected to window 20'));
      // The new window was joined (connect replayed) before the edit.
      expect(native.windows.last.received.map((r) => r.$1), [
        'palimpsest_connect',
        'palimpsest_edit',
      ]);
      final status = await l.call('palimpsest_status', {});
      expect(((status['connection'] as Map)['window'] as Map)['id'], 20);
      expect(status.containsKey('notice'), isFalse);
    },
  );

  test(
    'Palimpsest restarts with another document: a change for the old one is refused',
    () async {
      final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
      final l = link(native);
      addTearDown(l.close);
      await l.call('palimpsest_connect', {'client': 'Claude Code'});
      native.windows.first.open = false;
      native.windows.add(FakeWindow(20, document: 'B'));
      await expectLater(
        l.call('palimpsest_edit', edit),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('window 20'), contains('"B" open')),
          ),
        ),
      );
      // Having been told, the next change goes to B.
      final edited = await l.call('palimpsest_edit', edit);
      expect(edited['tool'], 'palimpsest_edit');
      expect(native.windows.last.received.last.$3, 'id-B');
    },
  );

  test('a change that may have arrived is never sent again', () async {
    final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
    final l = link(native);
    addTearDown(l.close);
    await l.call('palimpsest_connect', {'client': 'Claude Code'});
    native.failNext = {
      'reason': 'ended',
      'delivered': 'unknown',
      'error': 'ended while handling',
    };
    await expectLater(
      l.call('palimpsest_edit', edit),
      throwsA(isA<StateError>()),
    );
    expect(
      native.windows.first.received.where((r) => r.$1 == 'palimpsest_edit'),
      isEmpty,
    );
    // A read cut off the same way is asked again.
    native.failTool = 'palimpsest_read';
    native.failNext = {
      'reason': 'ended',
      'delivered': 'unknown',
      'error': 'ended while handling',
    };
    final read = await l.call('palimpsest_read', {'page': 1});
    expect(read['tool'], 'palimpsest_read');
  });

  test(
    'another assistant holding the window is reported, not retried',
    () async {
      final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
      final l = link(native);
      addTearDown(l.close);
      await l.call('palimpsest_connect', {'client': 'Claude Code'});
      native.failNext = {
        'reason': 'busy',
        'delivered': 'no',
        'error': 'Another assistant holds this Palimpsest window',
      };
      await expectLater(
        l.call('palimpsest_status', {}),
        throwsA(isA<StateError>()),
      );
    },
  );

  test('an idle helper lets go and attaches again on the next call', () async {
    final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
    final l = link(native, idle: const Duration(milliseconds: 20));
    addTearDown(l.close);
    await l.call('palimpsest_connect', {'client': 'Claude Code'});
    expect(native.windows.first.holder, 900);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(native.calls.last, 'disconnect');
    expect(native.windows.first.holder, isNull);
    // The subscription check does not reopen it.
    await expectLater(
      l.call('palimpsest_wait', {'timeout': 0}, background: true),
      throwsA(isA<StateError>()),
    );
    final status = await l.call('palimpsest_status', {});
    expect(status['tool'], 'palimpsest_status');
    expect(native.windows.first.received.map((r) => r.$1).toList().sublist(1), [
      'palimpsest_connect',
      'palimpsest_status',
    ]);
  });

  test('before connect, calls are refused without guessing a window', () async {
    final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
    final l = link(native);
    addTearDown(l.close);
    await expectLater(
      l.call('palimpsest_status', {}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'm',
          contains('palimpsest_connect'),
        ),
      ),
    );
    expect(native.calls, isEmpty);
  });

  test('the window closes and none opens: nothing is sent', () async {
    final native = FakeNative()..windows.add(FakeWindow(10, document: 'A'));
    final l = link(native);
    addTearDown(l.close);
    await l.call('palimpsest_connect', {'client': 'Claude Code'});
    native.windows.first.open = false;
    await expectLater(
      l.call('palimpsest_edit', edit),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'm',
          contains('closed and no other opened'),
        ),
      ),
    );
  });
}
