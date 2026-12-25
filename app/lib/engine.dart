import 'dart:async';
import 'dart:isolate';

import 'package:palimpsest_core/palimpsest_core.dart';

import 'desktop.dart';

/// The PDF engine as the window uses it: every call off the UI isolate, so
/// the window keeps drawing while a page is drawn or a file is saved.
abstract class Engine {
  /// One request (see native/src/api.cpp). Throws [EngineError].
  Future<Json> call(String op, [Json arguments = const {}]);

  /// A page, or a part of it, as pixels; null when it cannot be drawn. With
  /// [dark] its colours are turned for a dark window.
  Future<PagePixels?> render({
    required int doc,
    required int page,
    double scale = 1,
    List<double>? clip,
    DarkPaper? dark,
  });

  /// The system's file dialog ([PalimpsestNative.pick]); empty when cancelled.
  Future<List<String>> pick(
    String kind, {
    String? title,
    List<(String, String)> filters = const [],
    String? folder,
    String? name,
    String? extension,
  });
}

/// The engine on isolates of their own. The library keeps the open
/// documents for the whole process and takes one call at a time, so any
/// isolate may ask.
class IsolateEngine implements Engine {
  /// The window, which shows the file dialog itself on Linux.
  final Desktop? desktop;
  const IsolateEngine([this.desktop]);

  @override
  Future<Json> call(String op, [Json arguments = const {}]) async {
    final (reply, code, message) = await Isolate.run(_callTask(op, arguments));
    if (reply == null) throw EngineError(code!, message!);
    return reply;
  }

  // Built by functions of their own, so the closure an isolate is given
  // captures the values named here and nothing else.
  static (Json?, String?, String?) Function() _callTask(
    String op,
    Json arguments,
  ) => () {
    try {
      return (PalimpsestNative.load().call(op, arguments), null, null);
    } on EngineError catch (e) {
      return (null, e.code, e.message);
    } catch (e) {
      return (null, 'failed', '$e');
    }
  };

  @override
  Future<PagePixels?> render({
    required int doc,
    required int page,
    double scale = 1,
    List<double>? clip,
    DarkPaper? dark,
  }) => Isolate.run(_renderTask(doc, page, scale, clip, dark));

  static PagePixels? Function() _renderTask(
    int doc,
    int page,
    double scale,
    List<double>? clip,
    DarkPaper? dark,
  ) =>
      () => PalimpsestNative.load().render(
        doc: doc,
        page: page,
        scale: scale,
        clip: clip,
        dark: dark,
      );

  @override
  Future<List<String>> pick(
    String kind, {
    String? title,
    List<(String, String)> filters = const [],
    String? folder,
    String? name,
    String? extension,
  }) async =>
      await desktop?.pick({
        'kind': kind,
        'title': ?title,
        'filters': [
          for (final (name, patterns) in filters) [name, patterns],
        ],
        'folder': ?folder,
        'name': ?name,
        'extension': ?extension,
      }) ??
      await Isolate.run(
        _pickTask(kind, title, filters, folder, name, extension),
      );

  static List<String> Function() _pickTask(
    String kind,
    String? title,
    List<(String, String)> filters,
    String? folder,
    String? name,
    String? extension,
  ) =>
      () => PalimpsestNative.load().pick(
        kind,
        title: title,
        filters: filters,
        folder: folder,
        name: name,
        extension: extension,
      );
}

/// The engine on the calling isolate, answered at once (tests, and the
/// command line).
class DirectEngine implements Engine {
  final PalimpsestNative native;

  /// What the file dialog answers with, in tests.
  List<String> Function(String kind)? onPick;

  DirectEngine([PalimpsestNative? native, this.onPick])
    : native = native ?? PalimpsestNative.load();

  @override
  Future<Json> call(String op, [Json arguments = const {}]) {
    try {
      return Future.value(native.call(op, arguments));
    } catch (e, stack) {
      return Future.error(e, stack);
    }
  }

  @override
  Future<PagePixels?> render({
    required int doc,
    required int page,
    double scale = 1,
    List<double>? clip,
    DarkPaper? dark,
  }) => Future.value(
    native.render(doc: doc, page: page, scale: scale, clip: clip, dark: dark),
  );

  @override
  Future<List<String>> pick(
    String kind, {
    String? title,
    List<(String, String)> filters = const [],
    String? folder,
    String? name,
    String? extension,
  }) => Future.value(onPick?.call(kind) ?? const []);
}
