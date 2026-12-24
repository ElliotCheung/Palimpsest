/// FFI binding to palimpsest_native (native/src/api.cpp): the PDF engine, the
/// Windows file dialogs and the local assistant connection. One JSON request
/// in, one JSON reply out; page pictures come back as raw pixels.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

typedef _JsonCallC = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);
typedef _RenderC =
    Pointer<Uint8> Function(Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>);
typedef _FreePixelsC = Void Function(Pointer<Uint8>);
typedef _FreePixelsDart = void Function(Pointer<Uint8>);

/// What the engine refused, with a [code] that stays the same and a
/// [message] written for the person.
///
/// Codes: `not-pdf`, `locked`, `wrong-password`, `stale` (the page changed
/// since it was read), `not-found`, `ambiguous`, `no-glyph`, `no-item`,
/// `no-room` (the text finds no place on its pages), `no-page`,
/// `no-document`, `write`, `bad-request`, `pdf` (MuPDF's own complaint) and
/// `failed`.
class EngineError implements Exception {
  final String code, message;
  const EngineError(this.code, this.message);
  @override
  String toString() => message;
}

/// A drawn page, or a part of one: RGBA, four bytes a pixel, rows from the
/// top.
class PagePixels {
  final int width, height;
  final Uint8List rgba;
  const PagePixels(this.width, this.height, this.rgba);
}

/// The two colours a page is drawn between when it is drawn dark: what its
/// white and its black become, each red, green and blue from 0 to 255. The
/// other colours keep their hue, and photographs stay as they are.
class DarkPaper {
  final List<int> paper, ink;
  const DarkPaper({required this.paper, required this.ink});
}

class PalimpsestNative {
  final DynamicLibrary _lib;
  late final _callFn = _lib.lookupFunction<_JsonCallC, _JsonCallC>(
    'palimpsest_call',
  );
  late final _renderFn = _lib.lookupFunction<_RenderC, _RenderC>(
    'palimpsest_render',
  );
  late final _free = _lib.lookupFunction<_FreeC, _FreeDart>('palimpsest_free');
  late final _freePixels = _lib.lookupFunction<_FreePixelsC, _FreePixelsDart>(
    'palimpsest_free_pixels',
  );
  final _named = <String, Pointer<Utf8> Function(Pointer<Utf8>)>{};

  PalimpsestNative._(this._lib);

  static PalimpsestNative? _instance;

  static String get _fileName => Platform.isWindows
      ? 'palimpsest_native.dll'
      : Platform.isMacOS
      ? 'libpalimpsest_native.dylib'
      : 'libpalimpsest_native.so';

  /// Loads the library from PALIMPSEST_NATIVE, beside the executable, or the
  /// repo's build output. Throws with the places it looked.
  static PalimpsestNative load() {
    if (_instance != null) return _instance!;
    final name = _fileName;
    final candidates = <String>[
      ?Platform.environment['PALIMPSEST_NATIVE'],
      p.join(p.dirname(Platform.resolvedExecutable), name),
      // A built app: lib/ beside the program on Linux, Frameworks beside
      // MacOS in the bundle on macOS.
      p.join(p.dirname(Platform.resolvedExecutable), 'lib', name),
      p.normalize(
        p.join(
          p.dirname(Platform.resolvedExecutable),
          '..',
          'Frameworks',
          name,
        ),
      ),
    ];
    // Development: walk up from the script and from here to the repo's
    // build folder.
    for (final start in {
      if (Platform.script.isScheme('file'))
        p.dirname(p.fromUri(Platform.script)),
      Directory.current.path,
    }) {
      var dir = start;
      for (var i = 0; i < 6; i++) {
        candidates
          ..add(p.join(dir, 'build', 'native', 'Release', name))
          ..add(p.join(dir, 'build', 'native', name));
        dir = p.dirname(dir);
      }
    }
    for (final c in candidates) {
      if (!File(c).existsSync()) continue;
      if (Platform.isWindows) {
        // MuPDF's own DLL sits beside ours; loaded first, by its full path,
        // it is found wherever the process was started from.
        final mupdf = p.join(p.dirname(c), 'mupdfcpp64.dll');
        if (File(mupdf).existsSync()) DynamicLibrary.open(mupdf);
      }
      return _instance = PalimpsestNative._(DynamicLibrary.open(c));
    }
    throw StateError(
      '$name not found (run tool/build_native.ps1 on Windows or tool/build.sh elsewhere, or set PALIMPSEST_NATIVE). Looked in:\n  ${candidates.join('\n  ')}',
    );
  }

  Map<String, dynamic> _json(
    Pointer<Utf8> Function(Pointer<Utf8>) fn,
    Map<String, dynamic> request,
  ) {
    final input = jsonEncode(request).toNativeUtf8();
    try {
      final reply = fn(input);
      if (reply == nullptr) {
        throw const EngineError('failed', 'The PDF engine did not answer.');
      }
      try {
        final decoded =
            jsonDecode(reply.toDartString()) as Map<String, dynamic>;
        if (decoded['ok'] != true) {
          throw EngineError(
            decoded['code'] as String? ?? 'failed',
            decoded['error'] as String? ?? 'The PDF engine failed.',
          );
        }
        return decoded;
      } finally {
        _free(reply);
      }
    } finally {
      malloc.free(input);
    }
  }

  /// One engine request (see native/src/api.cpp for the ops). Throws
  /// [EngineError] when the engine refuses.
  Map<String, dynamic> call(
    String op, [
    Map<String, dynamic> arguments = const {},
  ]) => _json(_callFn, {...arguments, 'op': op});

  /// Draws [page] of [doc] at [scale] (1 is 72 pixels an inch); [clip] is a
  /// part of the page in points: left, top, right, bottom. With [dark] the
  /// drawing alone goes dark; the file does not. Null when the page cannot be
  /// drawn.
  PagePixels? render({
    required int doc,
    required int page,
    double scale = 1,
    List<double>? clip,
    DarkPaper? dark,
  }) {
    final input = jsonEncode({
      'doc': doc,
      'page': page,
      'scale': scale,
      'clip': ?clip,
      if (dark != null) 'dark': {'paper': dark.paper, 'ink': dark.ink},
    }).toNativeUtf8();
    final size = malloc<Int32>(2);
    try {
      final pixels = _renderFn(input, size, size + 1);
      if (pixels == nullptr) return null;
      try {
        final width = size.value, height = (size + 1).value;
        return PagePixels(
          width,
          height,
          Uint8List.fromList(pixels.asTypedList(width * height * 4)),
        );
      } finally {
        _freePixels(pixels);
      }
    } finally {
      malloc.free(size);
      malloc.free(input);
    }
  }

  Map<String, dynamic> _namedCall(String name, Map<String, dynamic> request) {
    final fn = _named[name] ??= _lib.lookupFunction<_JsonCallC, _JsonCallC>(
      name,
    );
    try {
      return _json(fn, request);
    } on EngineError catch (e) {
      // These calls answer with a plain message, as Folio's do.
      throw StateError(e.message);
    }
  }

  /// The local assistant connection (native/src/agent_pipe.cpp on Windows,
  /// agent_socket.cpp on Linux and macOS). The app calls start, describe,
  /// poll, reply and stop, and wait
  /// (which blocks until a request arrives) on an isolate of its own;
  /// `palimpsest.exe --mcp` calls windows, exchange and disconnect. Throws
  /// [StateError] with the transport's message.
  Map<String, dynamic> agent(
    String call, [
    Map<String, dynamic> request = const {},
  ]) {
    const calls = {
      'start',
      'stop',
      'poll',
      'wait',
      'reply',
      'describe',
      'exchange',
      'windows',
      'disconnect',
    };
    if (!calls.contains(call)) throw ArgumentError.value(call, 'call');
    return _namedCall('palimpsest_agent_$call', request);
  }

  /// The system's file dialog: [kind] open, openMany, save or folder;
  /// [filters] are (name, pattern) pairs such as ('PDF', '*.pdf'). Blocks
  /// until it closes, so call it off the UI isolate. Empty when cancelled.
  List<String> pick(
    String kind, {
    String? title,
    List<(String, String)> filters = const [],
    String? folder,
    String? name,
    String? extension,
  }) {
    final r = _namedCall('palimpsest_pick', {
      'kind': kind,
      'title': ?title,
      'filters': [
        for (final (name, pattern) in filters) [name, pattern],
      ],
      'folder': ?folder,
      'name': ?name,
      'extension': ?extension,
    });
    return (r['paths'] as List).cast<String>();
  }
}
