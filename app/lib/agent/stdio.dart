import 'dart:convert';
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';

import 'link.dart';
import 'mcp.dart';

const agentUsage =
    'Palimpsest assistant connection (local stdio MCP)\n'
    'Usage: palimpsest.exe --mcp [--key PAIRING_KEY]   (Windows)\n'
    '       palimpsest-mcp [--key PAIRING_KEY]         (Linux, macOS)\n'
    'Copy the command from Settings > Assistants in Palimpsest: its pairing key '
    'lets the app recognise this host. It connects to an open Palimpsest window '
    '(palimpsest_windows lists them; palimpsest_connect chooses one by document) and '
    'follows it when Palimpsest restarts. No network server, no model of its own.';

final _pairingKey = RegExp(r'^[A-Za-z0-9_-]{32,128}$');

/// Serves MCP over stdin/stdout for one assistant host and relays every
/// call to the open Palimpsest window. Runs without a window: as
/// `palimpsest.exe --mcp` on Windows, and as the helper `palimpsest-mcp`
/// (bin/palimpsest_mcp.dart) on Linux and macOS. Returns the process exit
/// code.
Future<int> runAgentStdio(List<String> arguments) async {
  var instance = 0;
  String? key;
  for (var i = 0; i < arguments.length; i++) {
    switch (arguments[i]) {
      case '--mcp':
        break;
      case '--help':
        stdout.writeln(agentUsage);
        await stdout.flush();
        return 0;
      case '--key':
        if (++i >= arguments.length || !_pairingKey.hasMatch(arguments[i])) {
          stderr.writeln(
            '--key needs the pairing key from Settings > Assistants.',
          );
          return 2;
        }
        key = arguments[i];
      // Diagnostics and tests: a specific Palimpsest process.
      case '--instance':
        final value = ++i < arguments.length
            ? int.tryParse(arguments[i]) ?? 0
            : 0;
        if (value <= 0 || value > 0xffffffff) {
          stderr.writeln('--instance needs a process ID.');
          return 2;
        }
        instance = value;
      default:
        stderr.writeln('Unknown argument. Use --mcp --help.');
        return 2;
    }
  }
  final native = PalimpsestNative.load();
  // Responses and notifications share stdout, one whole line at a time.
  var output = Future<void>.value();
  Future<void> send(Map<String, dynamic> message) =>
      output = output.then((_) async {
        stdout.writeln(jsonEncode(message));
        await stdout.flush();
      });
  final link = AgentLink(
    (call, request) async => native.agent(call, request),
    key: key,
    pinned: instance == 0 ? null : instance,
  );
  final server = AgentMcp(
    notify: send,
    background: (tool, arguments) =>
        link.call(tool, arguments, background: true),
    link.call,
  );
  try {
    await for (final line in agentLines(stdin)) {
      if (line.isEmpty) continue;
      final response = await server.handle(line);
      if (response != null) await send(response);
    }
  } finally {
    server.close();
    link.close();
    await output;
    try {
      native.agent('disconnect');
    } catch (_) {
      // Nothing is retried.
    }
  }
  return 0;
}
