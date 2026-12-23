import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as p;

import '../app_settings.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// No file open: one box for the file you bring, and the files you can
/// pick up again.
class StartPage extends StatefulWidget {
  final AppSettings settings;
  final ValueChanged<String> onOpen;

  /// Shows the file dialog.
  final VoidCallback onChoose;

  /// Why the last file did not open, when it did not.
  final ({String title, String? help, String? details})? problem;

  /// Starts setting up an assistant; offered until one is.
  final VoidCallback? onAssistant;

  const StartPage({
    super.key,
    required this.settings,
    required this.onOpen,
    required this.onChoose,
    this.problem,
    this.onAssistant,
  });

  @override
  State<StartPage> createState() => _StartPageState();
}

class _StartPageState extends State<StartPage> {
  final _path = TextEditingController();

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  /// What was typed or pasted: the path of a PDF.
  void _submit() {
    var path = _path.text.trim();
    if (path.length > 1 && path.startsWith('"') && path.endsWith('"')) {
      path = path.substring(1, path.length - 1);
    }
    if (path.isEmpty) {
      widget.onChoose();
      return;
    }
    if (File(path).existsSync()) {
      _path.clear();
      widget.onOpen(path);
    } else {
      notify(
        context,
        'Nothing was found at that path',
        message: 'Paste the full path of a PDF, or choose the file.',
        details: path,
        severity: InfoBarSeverity.warning,
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.settings,
    builder: (context, _) {
      final recent = widget.settings.recent;
      final problem = widget.problem;
      return LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(32, 56, 32, 56),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Which file today?',
                        textAlign: TextAlign.center,
                        style: context.serif(34),
                      ),
                      const SizedBox(height: 28),
                      if (problem != null) ...[
                        PlainError(
                          title: problem.title,
                          help: problem.help,
                          details: problem.details,
                          critical: true,
                        ),
                        const SizedBox(height: 16),
                      ],
                      AskBox(
                        controller: _path,
                        placeholder: 'Paste the path of a PDF',
                        submitIcon: AppIcons.chevron_right,
                        submitTooltip: 'Open it',
                        submitWhenEmpty: true,
                        onSubmit: _submit,
                        tools: [
                          Button(
                            key: const ValueKey('start-choose'),
                            onPressed: widget.onChoose,
                            child: iconLabel(
                              AppIcons.folder_open,
                              'Choose a PDF',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Palimpsest opens any PDF, also one with a password or a '
                        'form, and changes its text where it stands, so the '
                        'page keeps its layout.',
                        textAlign: TextAlign.center,
                        style: context.caption.copyWith(color: context.text3),
                      ),
                      if (widget.onAssistant case final setUp?
                          when widget.settings.hosts.isEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          alignment: WrapAlignment.center,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              'An assistant such as Claude Code can read a file with you and '
                              'suggest changes.',
                              style: context.caption.copyWith(
                                color: context.text3,
                              ),
                            ),
                            HyperlinkButton(
                              key: const ValueKey('start-assistant'),
                              onPressed: setUp,
                              child: const Text('Set one up'),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 44),
                      if (recent.isEmpty)
                        Text(
                          'The files you open will be listed here.',
                          textAlign: TextAlign.center,
                          style: context.bodySecondary,
                        )
                      else ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                          child: Text(
                            'Pick up where you left off',
                            style: context.caption.copyWith(
                              color: context.text3,
                            ),
                          ),
                        ),
                        for (final (i, file) in recent.indexed)
                          ResumeRow(
                            title: p.basename(file),
                            note: p.dirname(file),
                            onPressed: () => widget.onOpen(file),
                            action: i == 0
                                ? FilledButton(
                                    onPressed: () => widget.onOpen(file),
                                    child: const Text('Open'),
                                  )
                                : Button(
                                    onPressed: () => widget.onOpen(file),
                                    child: const Text('Open'),
                                  ),
                            trailing: Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: Tooltip(
                                message:
                                    'Remove from this list (the file stays '
                                    'where it is)',
                                child: IconButton(
                                  icon: Icon(
                                    AppIcons.cancel,
                                    size: 12,
                                    color: context.text3,
                                  ),
                                  onPressed: () => widget.settings.forget(file),
                                ),
                              ),
                            ),
                          ),
                        Container(height: 1, color: context.divider),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
