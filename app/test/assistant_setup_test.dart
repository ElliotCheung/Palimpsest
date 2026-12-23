// Setting an assistant up, from the start page to seeing it connected.
import 'dart:convert';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:palimpsest/agent/bridge.dart';
import 'package:palimpsest/app_settings.dart';

import 'support.dart';

void main() {
  testWidgets('from the start page to an assistant that is connected', (
    tester,
  ) async {
    final settings = AppSettings.memory()..assistants = false;
    final bridge = AgentBridge(
      settings,
      transport: NoPipe.new,
      tick: const Duration(hours: 1),
    );
    addTearDown(bridge.dispose);
    await openShell(tester, settings: settings, bridge: bridge);
    final start = find.byKey(const ValueKey('start-assistant'));

    // A look costs nothing.
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(settings.hosts.single.name, 'Claude Code');
    expect(settings.assistants, isTrue, reason: 'asking for one is a yes');
    expect(bridge.state, AgentState.listening);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(settings.hosts, isEmpty);

    await tester.tap(start);
    await tester.pumpAndSettle();
    final command = tester
        .widget<SelectableText>(
          find.descendant(
            of: find.byKey(const ValueKey('agent-setup')),
            matching: find.byType(SelectableText),
          ),
        )
        .data!;
    expect(command, contains('--scope user palimpsest -- '));
    final key = RegExp(r'--key (\S+)$').firstMatch(command)!.group(1)!;
    expect(find.byKey(const ValueKey('agent-connected')), findsNothing);
    await tester.runAsync(
      () => bridge.handle(
        1,
        jsonEncode({
          'tool': 'palimpsest_connect',
          'arguments': {'client': 'whatever it calls itself'},
          'key': key,
        }),
      ),
    );
    await tester.pumpAndSettle();
    expect(bridge.state, AgentState.attached, reason: 'let in without asking');
    expect(find.byKey(const ValueKey('agent-connected')), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(settings.hosts.single.keyHash, bridge.connectedKeyHash);
    expect(start, findsNothing, reason: 'offered until one is set up');

    bridge.disconnect();
    expect(bridge.connectedKeyHash, isNull);
    bridge.stop();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 300));
  });
}
