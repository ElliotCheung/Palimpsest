import 'dart:async';
import 'dart:convert';

import 'contract.dart';
import 'strict_json.dart';

typedef AgentCall =
    Future<Map<String, dynamic>> Function(
      String tool,
      Map<String, dynamic> arguments,
    );

/// Sends a JSON-RPC notification to the host (one stdout line).
typedef AgentNotify = void Function(Map<String, dynamic> message);

const agentProtocolVersion = '2025-11-25';

/// A minimal stdio MCP server: tools, read-only resources (with
/// subscriptions) and prompts. It holds no state about the document: every call
/// goes to the Palimpsest window, which owns every decision. Adapted from
/// Imprint.
class AgentMcp {
  final AgentCall call;

  /// The subscription check's call, when it differs from [call] (the helper
  /// does not keep or reopen a connection for it).
  final AgentCall? background;
  final AgentNotify? notify;
  final Duration watchEvery;
  bool _initialized = false, _ready = false;
  AgentMcp(
    this.call, {
    this.notify,
    this.background,
    this.watchEvery = const Duration(seconds: 1),
  });

  /// One request to the window at a time.
  Future<void> _lock = Future.value();
  Future<T> _exclusive<T>(Future<T> Function() action) {
    final previous = _lock;
    final done = Completer<void>();
    _lock = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  final _subscribed = <String>{};
  int? _cursor;
  int _foreground = 0;
  bool _checking = false;
  Timer? _watch;

  void close() {
    _watch?.cancel();
    _watch = null;
  }

  /// Asks the window what changed (without waiting) and tells the host
  /// about subscribed resources. A host call always goes first.
  Future<void> checkSubscriptions() async {
    if (_checking || _subscribed.isEmpty || _foreground > 0) return;
    _checking = true;
    try {
      final since = _cursor;
      final result = await _exclusive(
        () => (background ?? call)('palimpsest_wait', {
          'since': ?since,
          'timeout': 0,
        }),
      );
      _cursor = result['cursor'] as int?;
      final events = result['events'] as List? ?? const [];
      if (since == null || result['missed'] == true || events.isNotEmpty) {
        for (final uri in _subscribed.toList()) {
          notify?.call({
            'jsonrpc': '2.0',
            'method': 'notifications/resources/updated',
            'params': {'uri': uri},
          });
        }
      }
    } catch (_) {
      // Not connected yet, or the window is closed: nothing to report.
    } finally {
      _checking = false;
    }
  }

  Future<Map<String, dynamic>> _host(
    String tool,
    Map<String, dynamic> arguments,
  ) async {
    _foreground++;
    try {
      return await _exclusive(() => call(tool, arguments));
    } finally {
      _foreground--;
    }
  }

  /// Answers one JSON-RPC line; null for notifications.
  Future<Map<String, dynamic>?> handle(String line) async {
    Object? id;
    Map<String, dynamic> failure(int code, String message) => {
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': message},
    };
    dynamic parsed;
    try {
      parsed = decodeStrictJson(line, maxBytes: agentRequestLimit);
    } catch (_) {
      return failure(
        -32700,
        'Malformed, duplicate-key, overly nested or oversized JSON.',
      );
    }
    if (parsed is! Map<String, dynamic> ||
        parsed['jsonrpc'] != '2.0' ||
        parsed['method'] is! String ||
        (parsed.containsKey('id') &&
            parsed['id'] is! String &&
            parsed['id'] is! int)) {
      return failure(-32600, 'Invalid JSON-RPC request.');
    }
    id = parsed['id'];
    final method = parsed['method'] as String;
    if (id == null) {
      if (method == 'notifications/initialized' && _initialized) _ready = true;
      return null;
    }
    final params = parsed['params'] ?? <String, dynamic>{};
    if (params is! Map<String, dynamic>) {
      return failure(-32602, 'params must be an object.');
    }
    if (method != 'initialize' && method != 'ping' && !_ready) {
      return failure(-32002, 'Initialize the connection first.');
    }
    Map<String, dynamic> result;
    switch (method) {
      case 'initialize':
        if (_initialized ||
            params['protocolVersion'] is! String ||
            params['capabilities'] is! Map ||
            params['clientInfo'] is! Map) {
          return failure(-32602, 'Invalid or repeated initialization.');
        }
        _initialized = true;
        result = {
          'protocolVersion': agentProtocolVersion,
          'capabilities': {
            'tools': <String, dynamic>{},
            'resources': {'subscribe': true, 'listChanged': false},
            'prompts': {'listChanged': false},
          },
          'serverInfo': {'name': 'palimpsest', 'version': '0.1.0'},
          'instructions': agentInstructions,
        };
      case 'ping':
        result = {};
      case 'tools/list':
        result = {'tools': agentTools};
      case 'tools/call':
        final name = params['name'];
        final definition = agentTools
            .where((t) => t['name'] == name)
            .firstOrNull;
        if (definition == null) return failure(-32602, 'Unknown tool.');
        final arguments = params['arguments'] ?? <String, dynamic>{};
        try {
          validateAgentArguments(
            definition['inputSchema'] as Map<String, dynamic>,
            arguments,
          );
          final output = await _host(
            name as String,
            arguments as Map<String, dynamic>,
          );
          result = toolResult(output);
        } catch (error) {
          result = {
            'isError': true,
            'content': [
              {'type': 'text', 'text': _message(error)},
            ],
          };
        }
      case 'resources/list':
        result = {
          'resources': [for (final r in agentResources) r.toJson()],
        };
      case 'resources/templates/list':
        result = {'resourceTemplates': <Object>[]};
      case 'resources/read' || 'resources/subscribe' || 'resources/unsubscribe':
        final uri = params['uri'];
        final resource = agentResources.where((r) => r.uri == uri).firstOrNull;
        if (resource == null) return failure(-32002, 'Resource not found.');
        if (method == 'resources/subscribe') {
          _subscribed.add(resource.uri);
          _watch ??= Timer.periodic(watchEvery, (_) => checkSubscriptions());
          result = {};
        } else if (method == 'resources/unsubscribe') {
          _subscribed.remove(resource.uri);
          if (_subscribed.isEmpty) close();
          result = {};
        } else {
          try {
            final output = await _host(resource.tool, resource.arguments);
            result = {
              'contents': [
                {
                  'uri': resource.uri,
                  'mimeType': 'application/json',
                  'text': jsonEncode(output),
                },
              ],
            };
          } catch (error) {
            return failure(-32603, _message(error));
          }
        }
      case 'prompts/list':
        result = {'prompts': agentPrompts};
      case 'prompts/get':
        final name = params['name'];
        final arguments = params['arguments'] ?? <String, dynamic>{};
        final prompt = agentPrompts.where((p) => p['name'] == name).firstOrNull;
        if (prompt == null) return failure(-32602, 'Unknown prompt.');
        final allowed = {
          for (final a in prompt['arguments'] as List? ?? const [])
            (a as Map)['name'],
        };
        if (arguments is! Map<String, dynamic> ||
            arguments.keys.any((k) => !allowed.contains(k)) ||
            arguments.values.any((v) => v is! String || v.length > 20)) {
          return failure(-32602, 'Invalid prompt arguments.');
        }
        result = {
          'description': prompt['description'],
          'messages': [
            {
              'role': 'user',
              'content': {
                'type': 'text',
                'text': agentPromptText(name as String, arguments),
              },
            },
          ],
        };
      default:
        return failure(-32601, 'Method not found.');
    }
    return {'jsonrpc': '2.0', 'id': id, 'result': result};
  }
}

/// A tool's output as MCP content: an image (with its caption) or JSON.
Map<String, dynamic> toolResult(Map<String, dynamic> output) {
  if (output['imageBase64'] case final String image) {
    return {
      'content': [
        {
          'type': 'image',
          'data': image,
          'mimeType': output['imageMime'] ?? 'image/jpeg',
        },
        if (output['caption'] case final String caption)
          {'type': 'text', 'text': caption},
        if (output['notice'] case final String notice)
          {'type': 'text', 'text': notice},
      ],
    };
  }
  return {
    'content': [
      {'type': 'text', 'text': jsonEncode(output)},
    ],
    'structuredContent': output,
  };
}

String _message(Object error) => switch (error) {
  FormatException(:final message) => message,
  StateError(:final message) => message,
  _ => '$error',
};

/// Bounded UTF-8 lines: an oversized peer cannot fill memory through stdin.
Stream<String> agentLines(Stream<List<int>> input) async* {
  var line = <int>[];
  var oversized = false;
  await for (final chunk in input) {
    for (final byte in chunk) {
      if (byte == 10) {
        if (oversized) {
          yield '!oversized';
        } else {
          try {
            yield utf8.decode(line).trimRight();
          } on FormatException {
            yield '!invalid-utf8';
          }
        }
        line = [];
        oversized = false;
      } else if (!oversized) {
        if (line.length >= agentRequestLimit) {
          line.clear();
          oversized = true;
        } else {
          line.add(byte);
        }
      }
    }
  }
  if (line.isNotEmpty || oversized) yield '!incomplete-line';
}
