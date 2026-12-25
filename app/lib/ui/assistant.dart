import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:paper_clay/agent.dart';
import 'package:paper_clay/agent_now.dart';
import 'package:paper_clay/agent_setup.dart';
import 'package:paper_clay/agent_task.dart';
import 'package:paper_clay/glass.dart';

import '../agent/bridge.dart';
import '../agent/doing.dart';
import '../app_settings.dart';
import '../findings.dart';
import '../host.dart';
import '../session.dart';
import 'findings.dart' show findingFacts;
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// Shows on a page that the assistant is at it: a light goes over what it
/// reads, the edge glows of what it looks at.
class AssistantOnPage extends StatelessWidget {
  final ValueListenable<AgentDoing?>? doing;

  /// The page, from 0.
  final int page;
  final Widget child;
  const AssistantOnPage({
    super.key,
    required this.doing,
    required this.page,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final doing = this.doing;
    if (doing == null) return child;
    return ValueListenableBuilder(
      valueListenable: doing,
      builder: (context, now, child) => AgentTouched(
        active: now?.on(page) ?? false,
        working: true,
        task: now?.task,
        picture: true,
        child: child!,
      ),
      child: child,
    );
  }
}

/// What the assistant is on, in the corner of the pages. It stays there while
/// the pages move under it.
class AssistantTag extends StatelessWidget {
  final ValueListenable<AgentDoing?>? doing;
  const AssistantTag({super.key, required this.doing});

  @override
  Widget build(BuildContext context) {
    final doing = this.doing;
    if (doing == null) return const SizedBox.shrink();
    return ValueListenableBuilder(
      valueListenable: doing,
      builder: (context, now, _) => now == null
          ? const SizedBox.shrink()
          : IgnorePointer(
              // On a ground of its own: a page may lie under it.
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: context.card,
                  borderRadius: Metrics.overlayRadius,
                ),
                child: AgentTag(
                  [now.title, ?now.where].join(' · '),
                  key: const ValueKey('assistant-tag'),
                  working: true,
                  task: now.task,
                ),
              ),
            ),
    );
  }
}

/// Shown above everything while an assistant asks to connect.
class AssistantApproval extends StatelessWidget {
  final AgentBridge bridge;
  const AssistantApproval({super.key, required this.bridge});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: bridge,
    builder: (context, _) {
      if (bridge.state != AgentState.waiting) return const SizedBox.shrink();
      final ask = AgentAsk(
        title: '${bridge.clientName} asks to work on your PDFs',
        description:
            'It can read the open file with its comments, see pictures of its pages if '
            'you share them, take tables and texts out of it for you, and suggest '
            'changes. Nothing in the file changes without you, and it can only save a '
            'copy beside the original.',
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
      );
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: context.glass.floats
            ? GlassPane(radius: 18, weight: GlassWeight.thick, child: ask)
            : ask,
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

  /// Opens what it took out of the file, or the list of all that.
  final ValueChanged<Finding> onFinding;
  final VoidCallback onFindings;
  const AssistantRow({
    super.key,
    required this.bridge,
    required this.session,
    required this.onSuggestion,
    required this.onSuggestions,
    required this.onFinding,
    required this.onFindings,
  });

  /// What it took out of the file and nobody looked at yet.
  AgentNeed _given(List<Finding> fresh) => fresh.length > 1
      ? AgentNeed(
          'Extracted for you',
          count: fresh.length,
          detail: 'Show them under Extracted',
          onPressed: onFindings,
        )
      : AgentNeed(
          fresh.single.title,
          detail: findingFacts(fresh.single),
          onPressed: () => onFinding(fresh.single),
        );

  AgentNeed _need(List<Suggestion> waiting) {
    if (waiting.length > 1) {
      return AgentNeed(
        'Suggested changes',
        count: waiting.length,
        detail: 'Go through them',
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
      final fresh = [
        for (final f in session?.findings ?? const <Finding>[])
          if (!f.seen) f,
      ];
      final gone = presence == AgentPresence.off;
      if (gone && waiting.isEmpty && fresh.isEmpty) {
        return const SizedBox.shrink();
      }
      final now = bridge.doing.value;
      return AgentNow(
        gone ? waiting.lastOrNull?.by ?? fresh.last.by : bridge.clientName,
        key: const ValueKey('assistant-row'),
        presence: presence,
        doing: now?.title,
        task: now?.task ?? AgentTask.working,
        on: now?.where,
        note: gone ? 'Not connected' : null,
        needs: [
          if (fresh.isNotEmpty) _given(fresh),
          if (waiting.isNotEmpty) _need(waiting),
        ],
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
          'What it suggests waits under the pages and under Changes in the sidebar for '
          'you to accept or dismiss. Nothing in the file changes before that. What it '
          'took out for you is under Extracted.',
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
        'It reads the open file, takes tables and texts out of it, and suggests '
        'changes. Each change waits for you to accept or dismiss, and nothing in '
        'the file changes before that.',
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
