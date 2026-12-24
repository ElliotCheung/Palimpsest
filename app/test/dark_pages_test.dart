// Pages that go dark with the dark theme, and how to have them in their own
// colours. The engine draws them (core/test/dark_test.dart).
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/app_settings.dart';
import 'package:palimpsest/engine.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

/// Remembers on which paper pages were asked for.
class _Watched extends DirectEngine {
  final asked = <bool>[];
  @override
  Future<PagePixels?> render({
    required int doc,
    required int page,
    double scale = 1,
    List<double>? clip,
    DarkPaper? dark,
  }) {
    asked.add(dark != null);
    return super.render(
      doc: doc,
      page: page,
      scale: scale,
      clip: clip,
      dark: dark,
    );
  }
}

void main() {
  final button = find.byKey(const ValueKey('bar-paper'));

  testWidgets('pages are dark in the dark theme, and one button shows their '
      'own colours', (tester) async {
    final engine = _Watched(), settings = AppSettings.memory();
    final shell = await openShell(
      tester,
      file: data('pictures.pdf'),
      engine: engine,
      settings: settings,
      dark: true,
    );
    expect(engine.asked, isNotEmpty);
    expect(engine.asked, everyElement(isTrue));
    engine.asked.clear();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(settings.darkPages, isFalse);
    expect(engine.asked, isNotEmpty);
    expect(engine.asked, everyElement(isFalse));
    engine.asked.clear();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(settings.darkPages, isTrue);
    expect(engine.asked, contains(true));
    expect(shell.session!.changed, isFalse);
    await closeShell(tester);
  });

  testWidgets('the light theme shows them as they are, and offers nothing', (
    tester,
  ) async {
    final engine = _Watched();
    await openShell(tester, file: data('pictures.pdf'), engine: engine);
    expect(engine.asked, everyElement(isFalse));
    expect(button, findsNothing);
    await closeShell(tester);
  });

  test('the choice is kept', () {
    final folder = Directory.systemTemp.createTempSync('palimpsest-dark');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = p.join(folder.path, 'settings.json');
    expect(AppSettings.load(file).darkPages, isTrue);
    AppSettings.load(file).darkPages = false;
    expect(AppSettings.load(file).darkPages, isFalse);
  });
}
