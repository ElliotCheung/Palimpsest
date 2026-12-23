import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/agent.dart';
import 'package:paper_clay/agent_now.dart';
import 'package:paper_clay/agent_setup.dart';
import 'package:paper_clay/agent_task.dart';

import '../agent/bridge.dart';
import '../app_settings.dart';
import '../host.dart';
import '../session.dart';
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

/// What an assistant's host starts to reach this Palimpsest. [exe] is the
/// program to start, when it is not this one's own (see [assistantProgram]).
AgentServer assistantServer(String key, {String? exe}) => AgentServer(
  'palimpsest',
  program: exe ?? assistantProgram(),
  arguments: ['--mcp', '--key', key],
);

/// Goes with the person from choosing their assistant to seeing it connected.
/// Assistants are let in again if that was switched off: asking to set one up
/// is asking for that.
Future<void> setUpAssistant(
  BuildContext context,
  AppSettings settings, [
  AgentBridge? bridge,
]) {
  if (!settings.assistants) {
    settings.assistants = true;
    bridge?.start();
  }
  final key = newPairingKey();
  final hash = pairingKeyHash(key);
  return showAgentSetup(
    context,
    app: 'Palimpsest',
    server: assistantServer(key),
    onSave: (name) {
      final taken = {
        for (final h in settings.hosts)
          if (h.keyHash != hash) h.name,
      };
      var free = name;
      for (var n = 2; taken.contains(free); n++) {
        free = '$name $n';
      }
      settings.rememberHost(free, key);
    },
    onDiscard: () => settings.forgetHost(hash),
    changes: bridge ?? settings,
    connected: () => bridge?.connectedKeyHash == hash,
    ask: 'Connect to Palimpsest and tell me which file is open.',
    note:
        'It reads the open file and suggests changes. Each one waits for you to '
        'accept or dismiss, and nothing in the file changes before that.',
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
                'Claude Code, Claude Desktop, Codex or another. It shows what to '
                'do, step by step, and says when the assistant is there.',
            control: settings.hosts.isEmpty
                ? FilledButton(
                    key: const ValueKey('assistant-setup'),
                    onPressed: () => setUpAssistant(context, settings, b),
                    child: const Text('Set up…'),
                  )
                : Button(
                    key: const ValueKey('assistant-setup'),
                    onPressed: () => setUpAssistant(context, settings, b),
                    child: const Text('Set up…'),
                  ),
          ),
          for (final h in settings.hosts)
            SettingRow(
              title: h.name,
              description: b?.connectedKeyHash == h.keyHash
                  ? 'Connected now.'
                  : 'Connects without asking whenever Palimpsest is open.',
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
