import 'dart:convert';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:paper_clay/agent.dart';
import 'package:paper_clay/agent_now.dart';
import 'package:paper_clay/agent_task.dart';

import '../agent/bridge.dart';
import '../app_settings.dart';
import '../host.dart';
import '../session.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// Shown above everything while an assistant asks to connect.
class AssistantApproval extends StatelessWidget {
  final AgentBridge bridge;
  const AssistantApproval({super.key, required this.bridge});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: bridge,
    builder: (context, _) {
      if (bridge.state != AgentState.waiting) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: AgentAsk(
          title: '${bridge.clientName} asks to work on your PDFs',
          description:
              'It can read the open file, see pictures of its pages if you share them, '
              'and suggest changes for you to accept or dismiss. Nothing in the file '
              'changes without you, and it can only save a copy beside the original.',
          actions: [
            if (bridge.canRemember)
              FilledButton(
                onPressed: () => bridge.allow(remember: true),
                child: const Text('Always allow'),
              ),
            if (bridge.canRemember)
              Button(
                onPressed: bridge.allow,
                child: const Text('Allow this time'),
              )
            else
              FilledButton(
                onPressed: bridge.allow,
                child: const Text('Allow this time'),
              ),
            Button(onPressed: bridge.decline, child: const Text('Decline')),
          ],
        ),
      );
    },
  );
}

/// At the foot of the sidebar: what the assistant is on now, and over that
/// what it suggested and waits for the person. A click shows what it did.
///
/// Nothing when no assistant is there, unless one left suggestions behind.
class AssistantRow extends StatelessWidget {
  final AgentBridge bridge;

  /// The open file, if one is open.
  final DocSession? session;

  /// Goes to a suggestion on its page, and to the list of them all.
  final ValueChanged<Suggestion> onSuggestion;
  final VoidCallback onSuggestions;
  const AssistantRow({
    super.key,
    required this.bridge,
    required this.session,
    required this.onSuggestion,
    required this.onSuggestions,
  });

  AgentNeed _need(List<Suggestion> waiting) {
    if (waiting.length > 1) {
      return AgentNeed(
        'Suggested changes',
        count: waiting.length,
        detail: 'Show them under Changes',
        onPressed: onSuggestions,
      );
    }
    final one = waiting.single;
    return AgentNeed(
      'Suggestion on page ${one.page + 1}',
      detail: one.summary,
      onPressed: () => onSuggestion(one),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([bridge, bridge.doing, ?session]),
    builder: (context, _) {
      final presence = switch (bridge.state) {
        AgentState.attached => AgentPresence.connected,
        AgentState.waiting => AgentPresence.asking,
        _ => AgentPresence.off,
      };
      final waiting = session?.waiting ?? const <Suggestion>[];
      final gone = presence == AgentPresence.off;
      if (gone && waiting.isEmpty) return const SizedBox.shrink();
      final now = bridge.doing.value;
      return AgentNow(
        gone ? waiting.last.by : bridge.clientName,
        key: const ValueKey('assistant-row'),
        presence: presence,
        doing: now?.title,
        task: now?.task ?? AgentTask.working,
        on: now?.where,
        note: gone ? 'Not connected' : null,
        needs: [if (waiting.isNotEmpty) _need(waiting)],
        tooltip: 'What the assistant did',
        onPressed: () => showAssistantActivity(context, bridge),
      );
    },
  );
}

Future<void> showAssistantActivity(BuildContext context, AgentBridge bridge) =>
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) => ListenableBuilder(
        listenable: Listenable.merge([bridge, bridge.doing]),
        builder: (context, _) => PaperDialog(
          constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
          title: Text(
            bridge.clientName.isEmpty ? 'Assistant' : bridge.clientName,
          ),
          content: _Activity(bridge: bridge),
          actions: [
            if (bridge.state == AgentState.attached)
              Button(
                onPressed: () {
                  bridge.disconnect();
                  Navigator.of(context).pop();
                },
                child: const Text('Disconnect'),
              ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
      barrierColor: dialogScrim,
    );

class _Activity extends StatelessWidget {
  final AgentBridge bridge;
  const _Activity({required this.bridge});

  @override
  Widget build(BuildContext context) {
    if (bridge.activity.isEmpty) {
      return Text('Nothing yet.', style: context.bodySecondary);
    }
    String time(DateTime t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'What it suggests waits under Changes in the sidebar for you to accept or dismiss. '
          'Nothing in the file changes before that.',
          style: context.caption,
        ),
        const SizedBox(height: 12),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            children: [
              if (bridge.doing.value case final now?)
                AgentWorkRow(
                  [now.title, ?now.where].join(' · '),
                  time: time(DateTime.now()),
                  state: AgentWork.working,
                  task: now.task,
                ),
              for (final a in bridge.activity)
                AgentWorkRow(
                  a.text,
                  time: time(a.at),
                  state: a.failed ? AgentWork.failed : AgentWork.done,
                  task: a.task,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The command an assistant host runs to reach this Palimpsest. [exe] is
/// the program to start, when it is not this one's own (see
/// [assistantProgram]).
String assistantCommand(String key, {String? exe}) {
  final path = exe ?? assistantProgram();
  return 'claude mcp add palimpsest -- "$path" --mcp --key $key';
}

String assistantConfig(String key, {String? exe}) =>
    const JsonEncoder.withIndent('  ').convert({
      'mcpServers': {
        'palimpsest': {
          'command': exe ?? assistantProgram(),
          'args': ['--mcp', '--key', key],
        },
      },
    });

/// Sets up a host: asks its name, then shows the command once.
Future<void> setUpAssistant(BuildContext context, AppSettings settings) async {
  final name = await showTextPrompt(
    context,
    title: 'Set up an assistant',
    label: 'Its name in Palimpsest',
    initial: 'Claude Code',
    help:
        'Palimpsest makes a pairing key for it. With the key it connects without asking; '
        'you can forget it here at any time.',
  );
  final clean = name?.trim() ?? '';
  if (clean.isEmpty || !context.mounted) return;
  final key = settings.addHost(clean);
  await showDialog<void>(
    context: context,
    builder: (context) => PaperDialog(
      constraints: const BoxConstraints(maxWidth: 680),
      title: Text('Connect $clean'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('For Claude Code, run this once in a terminal:'),
          const SizedBox(height: 8),
          _CopyBox(assistantCommand(key)),
          const SizedBox(height: 16),
          const Text(
            'Other MCP hosts: add this server to their configuration:',
          ),
          const SizedBox(height: 8),
          _CopyBox(assistantConfig(key)),
          const SizedBox(height: 12),
          Text(
            'The key is shown only now. Palimpsest must be open for the assistant to connect, '
            'and it works on the file open in the window.',
            style: context.caption,
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    ),
    barrierColor: dialogScrim,
  );
}

class _CopyBox extends StatelessWidget {
  final String text;
  const _CopyBox(this.text);

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
    decoration: BoxDecoration(
      color: context.subtle,
      border: Border.all(color: context.stroke),
      borderRadius: Metrics.controlRadius,
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: SelectableText(text, style: context.mono)),
        Tooltip(
          message: 'Copy',
          child: IconButton(
            icon: const Icon(AppIcons.copy, size: 14),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (context.mounted) notify(context, 'Copied');
            },
          ),
        ),
      ],
    ),
  );
}

/// Settings › Assistants.
class AssistantSettings extends StatelessWidget {
  final AppSettings settings;
  final AgentBridge? bridge;
  const AssistantSettings({super.key, required this.settings, this.bridge});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([settings, ?bridge]),
    builder: (context, _) {
      final b = bridge;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingRow(
            title: 'Let assistants connect',
            description: b?.error != null
                ? 'Unavailable: ${b!.error}'
                : 'Only programs you run on this computer can connect, one at a time, and each must be allowed.',
            control: ToggleSwitch(
              checked: settings.assistants,
              onChanged: (on) {
                settings.assistants = on;
                on ? b?.start() : b?.stop();
              },
            ),
          ),
          SettingRow(
            title: 'Share pictures of pages',
            description:
                'Connected assistants may look at a page as a picture, to see its layout or a scan. They read the text either way.',
            control: ToggleSwitch(
              checked: settings.sharePages,
              onChanged: (on) => settings.sharePages = on,
            ),
          ),
          if (b != null && settings.assistants)
            SettingRow(
              title: switch (b.state) {
                AgentState.attached => 'Connected: ${b.clientName}',
                AgentState.waiting => '${b.clientName} asks to connect',
                _ => 'No assistant connected',
              },
              description: switch (b.state) {
                AgentState.attached =>
                  b.remembered
                      ? 'Set up in Palimpsest.'
                      : 'Allowed for this session.',
                AgentState.waiting =>
                  'Allow or decline it at the top of the window.',
                _ => 'Waiting for one to connect.',
              },
              control: Wrap(
                spacing: 8,
                children: [
                  if (b.activity.isNotEmpty)
                    Button(
                      onPressed: () => showAssistantActivity(context, b),
                      child: const Text('Activity'),
                    ),
                  if (b.state == AgentState.attached ||
                      b.state == AgentState.waiting)
                    Button(
                      onPressed: b.disconnect,
                      child: const Text('Disconnect'),
                    ),
                ],
              ),
            ),
          SettingRow(
            title: 'Set up an assistant',
            description:
                'Gives it a pairing key, so it connects without asking each time.',
            control: Button(
              onPressed: () => setUpAssistant(context, settings),
              child: const Text('Set up…'),
            ),
          ),
          for (final h in settings.hosts)
            SettingRow(
              title: h.name,
              description: 'Connects without asking.',
              control: HyperlinkButton(
                onPressed: () => settings.forgetHost(h.keyHash),
                child: const Text('Forget'),
              ),
            ),
        ],
      );
    },
  );
}
