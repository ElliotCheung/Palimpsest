import 'package:fluent_ui/fluent_ui.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import '../host.dart';
import '../session.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// A short message at the bottom of the window. A warning or an error says
/// what happened in plain words and folds the raw text under Details; with
/// [stays] it does not leave by itself (a problem that still holds).
void notify(
  BuildContext context,
  String title, {
  String? message,
  String? details,
  InfoBarSeverity severity = InfoBarSeverity.info,
  bool stays = false,
}) {
  if (severity == InfoBarSeverity.warning ||
      severity == InfoBarSeverity.error) {
    showProblem(
      context,
      title,
      help: message,
      details: details,
      critical: severity == InfoBarSeverity.error,
      stays: stays,
    );
    return;
  }
  if (message == null) {
    showToast(context, title);
    return;
  }
  showMessage(
    context,
    duration: const Duration(seconds: 10),
    builder: (context, close) => InfoBar(
      title: Text(title),
      content: Text(message),
      severity: severity,
      onClose: close,
    ),
  );
}

/// Says why something was not done. What the engine or the session refused
/// is already in words for the person; anything else is a fault, with its
/// raw text under Details.
void refused(BuildContext context, Object error) {
  switch (error) {
    case EngineError(code: 'pdf' || 'failed' || 'memory'):
      notify(
        context,
        'That did not work, and nothing was changed',
        message: 'Try it again. If it keeps happening, the details say why.',
        details: error.message,
        severity: InfoBarSeverity.error,
      );
    case EngineError():
      notify(context, error.message, severity: InfoBarSeverity.warning);
    case Refused():
      notify(context, error.message, severity: InfoBarSeverity.warning);
    default:
      notify(
        context,
        'That did not work, and nothing was changed',
        message: 'Try it again. If it keeps happening, the details say why.',
        details: '$error',
        severity: InfoBarSeverity.error,
      );
  }
}

/// Runs a person's action; what is refused becomes a message, not a crash.
Future<T?> attempt<T>(BuildContext context, Future<T> Function() action) async {
  try {
    return await action();
  } catch (e) {
    if (context.mounted) refused(context, e);
    return null;
  }
}

Future<T?> paperDialog<T>(BuildContext context, WidgetBuilder builder) =>
    showDialog<T>(
      context: context,
      builder: builder,
      barrierColor: dialogScrim,
    );

Future<bool> showConfirm(
  BuildContext context,
  String title,
  String message, {
  String action = 'Continue',
}) async =>
    await paperDialog<bool>(
      context,
      (context) => PaperDialog(
        constraints: const BoxConstraints(maxWidth: 520),
        title: Text(title),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          Button(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(context, false),
          ),
          FilledButton(
            child: Text(action),
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    ) ??
    false;

/// What to do with changes that are not saved, before the file is left.
enum Leave { save, discard, stay }

/// Asked before a file with unsaved changes is closed: they would be lost.
Future<Leave> askToSave(BuildContext context, String name) async =>
    await paperDialog<Leave>(
      context,
      (context) => PaperDialog(
        constraints: const BoxConstraints(maxWidth: 520),
        title: Text('Save the changes to $name?'),
        content: const Text(
          'They are only in this window so far. If you do not save them, '
          'they are gone when the file closes.',
        ),
        actions: [
          Button(
            key: const ValueKey('leave-stay'),
            child: const Text('Keep it open'),
            onPressed: () => Navigator.pop(context, Leave.stay),
          ),
          Button(
            key: const ValueKey('leave-discard'),
            child: const Text('Close without saving'),
            onPressed: () => Navigator.pop(context, Leave.discard),
          ),
          FilledButton(
            key: const ValueKey('leave-save'),
            child: const Text('Save'),
            onPressed: () => Navigator.pop(context, Leave.save),
          ),
        ],
      ),
    ) ??
    Leave.stay;

/// One text value. With [secret] it is typed unseen (a password).
Future<String?> showTextPrompt(
  BuildContext context, {
  required String title,
  required String label,
  String initial = '',
  String action = 'Save',
  String? help,
  bool secret = false,
}) => paperDialog<String>(
  context,
  (_) => _TextPrompt(
    title: title,
    label: label,
    initial: initial,
    action: action,
    help: help,
    secret: secret,
  ),
);

class _TextPrompt extends StatefulWidget {
  final String title, label, initial, action;
  final String? help;
  final bool secret;
  const _TextPrompt({
    required this.title,
    required this.label,
    required this.initial,
    required this.action,
    required this.help,
    required this.secret,
  });

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PaperDialog(
    constraints: const BoxConstraints(maxWidth: 540),
    title: Text(widget.title),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.help != null) ...[
          Text(widget.help!),
          const SizedBox(height: 12),
        ],
        InfoLabel(
          label: widget.label,
          child: widget.secret
              ? PasswordBox(
                  key: const ValueKey('prompt-field'),
                  controller: _controller,
                  autofocus: true,
                  onSubmitted: (value) => Navigator.pop(context, value),
                )
              : TextBox(
                  key: const ValueKey('prompt-field'),
                  decoration: fieldBox(context),
                  foregroundDecoration: fieldEdge,
                  controller: _controller,
                  autofocus: true,
                  onSubmitted: (value) => Navigator.pop(context, value),
                ),
        ),
      ],
    ),
    actions: [
      Button(
        child: const Text('Cancel'),
        onPressed: () => Navigator.pop(context),
      ),
      FilledButton(
        key: const ValueKey('prompt-ok'),
        child: Text(widget.action),
        onPressed: () => Navigator.pop(context, _controller.text),
      ),
    ],
  );
}

/// How a copy is to be protected: as the file is, not at all, or with a
/// password of its own.
typedef Protection = ({String protect, String? password});

/// Asks how the saved file is to be protected.
Future<Protection?> askProtection(BuildContext context, DocInfo info) =>
    paperDialog<Protection>(context, (_) => _ProtectionDialog(info: info));

class _ProtectionDialog extends StatefulWidget {
  final DocInfo info;
  const _ProtectionDialog({required this.info});

  @override
  State<_ProtectionDialog> createState() => _ProtectionDialogState();
}

class _ProtectionDialogState extends State<_ProtectionDialog> {
  var _protect = 'keep';
  final _password = TextEditingController();
  final _again = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final info = widget.info;
    final mismatch =
        _protect == 'password' &&
        _again.text.isNotEmpty &&
        _again.text != _password.text;
    final ready =
        _protect != 'password' ||
        (_password.text.isNotEmpty && _again.text == _password.text);
    return PaperDialog(
      constraints: const BoxConstraints(maxWidth: 540),
      title: const Text('Protection of the saved file'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ChoiceCard(
            key: const ValueKey('protect-keep'),
            title: info.encrypted ? 'Keep it as it is' : 'No password',
            note: info.encrypted
                ? 'The file keeps its password and what its owner allowed (${info.encryption}).'
                : 'Anyone who has the file can open it.',
            selected: _protect == 'keep',
            onPressed: () => setState(() => _protect = 'keep'),
          ),
          const SizedBox(height: 8),
          if (info.encrypted) ...[
            ChoiceCard(
              key: const ValueKey('protect-none'),
              title: 'Take the protection off',
              note: info.mayUnprotect
                  ? 'The saved file opens without a password, with nothing held back.'
                  : 'Only the owner password allows this. Enter it first, under File facts.',
              selected: _protect == 'none',
              onPressed: info.mayUnprotect
                  ? () => setState(() => _protect = 'none')
                  : null,
            ),
            const SizedBox(height: 8),
          ],
          ChoiceCard(
            key: const ValueKey('protect-password'),
            title: info.encrypted ? 'Set another password' : 'Set a password',
            note: info.mayUnprotect
                ? 'The saved file asks for it when it is opened (AES, 256 bit).'
                : 'Only the owner password allows this. Enter it first, under File facts.',
            selected: _protect == 'password',
            onPressed: info.mayUnprotect
                ? () => setState(() => _protect = 'password')
                : null,
          ),
          if (_protect == 'password') ...[
            const SizedBox(height: 12),
            InfoLabel(
              label: 'Password',
              child: PasswordBox(
                key: const ValueKey('protect-new'),
                controller: _password,
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(height: 8),
            InfoLabel(
              label: 'The same once more',
              child: PasswordBox(
                key: const ValueKey('protect-again'),
                controller: _again,
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(height: 8),
            Hint(
              mismatch
                  ? 'The two are not the same yet.'
                  : 'Palimpsest does not keep it. Without it the file cannot be opened again.',
              tone: mismatch ? ChipTone.warn : ChipTone.neutral,
            ),
          ],
        ],
      ),
      actions: [
        Button(
          child: const Text('Cancel'),
          onPressed: () => Navigator.pop(context),
        ),
        FilledButton(
          key: const ValueKey('protect-ok'),
          onPressed: ready
              ? () => Navigator.pop(context, (
                  protect: _protect,
                  password: _protect == 'password' ? _password.text : null,
                ))
              : null,
          child: const Text('Choose where to save'),
        ),
      ],
    );
  }
}

/// Every key the window answers to, on one sheet (F1, or Search).
class ShortcutsSheet extends StatelessWidget {
  const ShortcutsSheet({super.key});

  static const _keys = [
    (
      'Anywhere',
      [
        ('Ctrl O', 'Open a PDF'),
        ('Ctrl K', 'Search pages, contents and actions'),
        ('Ctrl B', 'Show or hide the sidebar'),
        ('Ctrl ,', 'Settings'),
        ('F1', 'This list'),
      ],
    ),
    (
      'In a file',
      [
        ('Ctrl F', 'Find words in the file'),
        ('F3', 'Next place they were found (Shift F3: the one before)'),
        ('Ctrl S', 'Save'),
        ('Ctrl Shift S', 'Save a copy'),
        ('Ctrl Z', 'Undo the last change'),
        ('Ctrl Y', 'Put it back (also Ctrl Shift Z)'),
        ('Ctrl +', 'Larger'),
        ('Ctrl −', 'Smaller'),
        ('Ctrl 0', 'Fit the page to the window’s width'),
        ('Ctrl wheel', 'Larger or smaller'),
        ('F2', 'Switch between reading and editing'),
      ],
    ),
    (
      'Reading',
      [
        ('Drag', 'Select text; double-click selects a word'),
        ('Ctrl C', 'Copy what is selected'),
      ],
    ),
    (
      'Editing',
      [
        ('Click', 'Put the cursor in the text and type; or pick a picture'),
        ('Drag', 'Select text; Shift click selects up to there'),
        ('Double click', 'Select a word; a third click all of the paragraph'),
        ('Enter', 'Split the paragraph; at its end, start another one'),
        ('Ctrl B  Ctrl I', 'Bold, italic: what is selected, or all of it'),
        ('Up Down', 'Also from one paragraph to the next'),
        ('Ctrl Enter', 'Keep what was typed'),
        ('Backspace', 'At a paragraph\'s start: join it with the one before'),
        (
          'Delete',
          'At its end: join it with the one after; or remove what is picked',
        ),
        ('Esc', 'Take back what was typed; let go of what is picked'),
      ],
    ),
    (
      'Moving and sizing, while editing',
      [
        ('Click', 'On the edge or the grip of a paragraph: pick all of it'),
        ('Drag', 'The edge or the grip moves it; the handles size it'),
        ('Shift click', 'Pick one more, or let it go'),
        ('Drag', 'Over empty paper: pick everything it goes round'),
        ('Alt click', 'Pick one line; Alt drag moves it'),
        ('Ctrl drag', 'Move without lining up with the rest'),
        ('Arrow keys', 'Move what is picked a point (with Shift: ten)'),
        ('Alt arrows', 'Make it wider, narrower, longer or shorter'),
        ('Shift drag', 'Size a picture without keeping its shape'),
        ('Enter', 'Type in the paragraph that is picked'),
        ('Delete', 'Remove what is picked'),
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) => PaperDialog(
    constraints: const BoxConstraints(maxWidth: 560),
    title: const Text('Keyboard shortcuts'),
    content: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (group, keys) in _keys) ...[
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 4),
              child: Text(group, style: context.bodyStrong),
            ),
            for (final (key, what) in keys)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    SizedBox(
                      width: 130,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Kbd(shortcut(key)),
                      ),
                    ),
                    Expanded(child: Text(shortcut(what), style: context.body)),
                  ],
                ),
              ),
          ],
        ],
      ),
    ),
    actions: [
      FilledButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    ],
  );
}
