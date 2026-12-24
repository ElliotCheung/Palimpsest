import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest/session.dart';

import 'support.dart';

/// A window's worth of state without the window: settings, the bridge and
/// one open file.
class Rig {
  final settings = AppSettings.memory();
  final engine = DirectEngine();
  final pipe = NoPipe();
  late final AgentBridge bridge;
  DocSession? session;

  /// Where the files it opens are copied to.
  final Directory tmp;

  Rig(this.tmp) {
    bridge = AgentBridge(
      settings,
      transport: () => pipe,
      tick: const Duration(hours: 1),
    )..start();
  }

  Future<DocSession> open(String name, {String? password}) async {
    final s = await DocSession.open(engine, copyOf(tmp, name));
    if (password != null) await s.unlock(password);
    session?.dispose();
    session = s;
    bridge.session = s;
    return s;
  }

  /// Opens the file at [path] itself.
  Future<DocSession> openAt(String path) async {
    session?.dispose();
    return bridge.session = session = await DocSession.open(engine, path);
  }

  /// One call from the helper [client], as the pipe would deliver it.
  Future<Map<String, dynamic>> call(
    String tool, [
    Map<String, dynamic> arguments = const {},
    int client = 1,
    String? key,
    String? document,
  ]) => bridge.handle(
    client,
    jsonEncode({
      'tool': tool,
      'arguments': arguments,
      'key': ?key,
      'document': ?document,
    }),
  );

  /// Connects [client] as "Claude Code" and lets it in.
  Future<void> connect([int client = 1]) async {
    await call('palimpsest_connect', {'client': 'Claude Code'}, client);
    bridge.allow();
  }

  void dispose() {
    bridge.dispose();
    session?.dispose();
  }
}

Matcher refusesWith(String words) => throwsA(
  predicate(
    (Object e) =>
        '$e'.contains(words) || (e is StateError && e.message.contains(words)),
    'says "$words"',
  ),
);
