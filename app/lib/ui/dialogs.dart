import 'package:fluent_ui/fluent_ui.dart';
import 'package:palimpsest_core/palimpsest_core.dart';

import '../session.dart';
import 'keys.dart';
import 'theme.dart';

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
  (_) => PaperPrompt(
    title: title,
    label: label,
    initial: initial,
    action: action,
    help: help,
    secret: secret,
  ),
);

/// What the person wants of a link: that it leads to [aim], that they show the
/// place in the file ([point]), or that it goes ([remove]).
typedef LinkWish = ({LinkAim? aim, bool point, bool remove});

/// The address in what was typed: "example.com" is one on the web, and
/// "a@example.com" one to write to. Null when it is none a link can lead to.
String? linkAddress(String typed) {
  final text = typed.trim();
  if (text.isEmpty || text.contains(RegExp(r'\s'))) return null;
  final scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.\-]*):(?!\d)').firstMatch(text);
  if (scheme != null) {
    final known = const {
      'http',
      'https',
      'mailto',
    }.contains(scheme[1]!.toLowerCase());
    final rest = text.substring(scheme.end).replaceAll('/', '');
    return known && rest.isNotEmpty ? text : null;
  }
  if (RegExp(r'^[^@/]+@[^@/]+\.[^@/]+$').hasMatch(text)) return 'mailto:$text';
  final uri = Uri.tryParse('https://$text');
  return uri != null && uri.host.contains('.') && !uri.host.endsWith('.')
      ? 'https://$text'
      : null;
}

/// Asks where a link is to lead. [now] is where it leads already.
Future<LinkWish?> askLink(
  BuildContext context, {
  required int pages,
  String words = '',
  PageLink? now,
}) => paperDialog<LinkWish>(
  context,
  (_) => _LinkDialog(pages: pages, words: words, now: now),
);

class _LinkDialog extends StatefulWidget {
  final int pages;
  final String words;
  final PageLink? now;
  const _LinkDialog({
    required this.pages,
    required this.words,
    required this.now,
  });

  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  late bool _inFile = widget.now?.page != null;
  // Words that are an address themselves are most likely the one meant.
  late final _address = TextEditingController(
    text: widget.now?.uri ?? linkAddress(widget.words) ?? '',
  );
  late final _page = TextEditingController(
    text: widget.now?.page == null ? '' : '${widget.now!.page! + 1}',
  );

  @override
  void dispose() {
    _address.dispose();
    _page.dispose();
    super.dispose();
  }

  LinkAim? get _aim {
    if (!_inFile) {
      final uri = linkAddress(_address.text);
      return uri == null ? null : (uri: uri, page: null, y: null);
    }
    final page = int.tryParse(_page.text.trim());
    if (page == null || page < 1 || page > widget.pages) return null;
    final now = widget.now;
    // The same page: the place on it stays.
    return (uri: null, page: page - 1, y: now?.page == page - 1 ? now!.y : 0);
  }

  void _done() {
    if (_aim case final aim?) {
      Navigator.pop<LinkWish>(context, (aim: aim, point: false, remove: false));
    }
  }

  @override
  Widget build(BuildContext context) {
    final wrong = !_inFile && _address.text.trim().isNotEmpty && _aim == null;
    return PaperDialog(
      constraints: const BoxConstraints(maxWidth: 540),
      title: Text(widget.now == null ? 'Add a link' : 'Change the link'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Segmented<bool>(
            keyPrefix: 'link-to',
            items: const [
              (false, 'An address'),
              (true, 'A place in this file'),
            ],
            selected: _inFile,
            onChanged: (v) => setState(() => _inFile = v),
          ),
          const SizedBox(height: 14),
          if (!_inFile) ...[
            InfoLabel(
              label: 'Web address or e-mail address',
              child: TextBox(
                key: const ValueKey('link-address'),
                controller: _address,
                autofocus: true,
                placeholder: 'example.com',
                decoration: fieldBox(context),
                foregroundDecoration: fieldEdge,
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _done(),
              ),
            ),
            if (wrong) ...[
              const SizedBox(height: 8),
              const Hint(
                'A link can lead to a web address or an e-mail address.',
                icon: AppIcons.warning,
                tone: ChipTone.warn,
              ),
            ],
          ] else
            Wrap(
              spacing: 12,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.end,
              children: [
                SizedBox(
                  width: 170,
                  child: InfoLabel(
                    label: 'Page, from 1 to ${widget.pages}',
                    child: TextBox(
                      key: const ValueKey('link-page'),
                      controller: _page,
                      autofocus: true,
                      decoration: fieldBox(context),
                      foregroundDecoration: fieldEdge,
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _done(),
                    ),
                  ),
                ),
                Button(
                  key: const ValueKey('link-point'),
                  onPressed: () => Navigator.pop<LinkWish>(context, (
                    aim: null,
                    point: true,
                    remove: false,
                  )),
                  child: const Text('Show the line in the file…'),
                ),
              ],
            ),
        ],
      ),
      actions: [
        if (widget.now != null)
          Button(
            key: const ValueKey('link-take-off'),
            onPressed: () => Navigator.pop<LinkWish>(context, (
              aim: null,
              point: false,
              remove: true,
            )),
            child: const Text('Remove the link'),
          ),
        Button(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const ValueKey('link-ok'),
          onPressed: _aim == null ? null : _done,
          child: Text(widget.now == null ? 'Link' : 'Change'),
        ),
      ],
    );
  }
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

/// The keys and what they do, as the system the app runs on has them.
class ShortcutsSheet extends StatelessWidget {
  const ShortcutsSheet({super.key});

  /// Given as on Windows; [keyName] makes a Mac's of them.
  static List<(String, List<(String, String)>)> _keys() {
    final mac = AppKeys.mac;
    return [
      (
        'Everywhere',
        [
          ('Ctrl O', 'Open a PDF'),
          ('Ctrl K', 'Search files, pages and actions'),
          (
            mac
                ? 'Ctrl B  Control Ctrl S'
                : linuxKeys
                ? 'Ctrl B  F9'
                : 'Ctrl B',
            'Show or hide the sidebar',
          ),
          (mac ? 'Control Ctrl F' : 'F11', 'Fill the screen, or leave it'),
          ('Ctrl W', 'Close the file; with none open, the window'),
          ('Ctrl Q', 'Quit'),
          ('Ctrl ,', 'Settings'),
          ('F1  Ctrl ?', 'This list'),
        ],
      ),
      (
        'Going through a file',
        [
          ('Space', 'A window on; with Shift, back'),
          ('Page Down  Page Up', 'The same, also while you type'),
          ('Up Down', 'A few lines'),
          ('Left Right', 'The page before or after, or across a wide one'),
          (
            mac ? 'Alt Down  Alt Up' : 'Ctrl Page Down',
            mac
                ? 'The next page, or the one before'
                : 'The next page (Ctrl Page Up: the one before)',
          ),
          (
            mac ? 'Ctrl Up  Ctrl Down' : 'Home  End',
            'The start or the end of the file',
          ),
          (goToPageKeys, 'Go to a page by its number'),
          (backKeys, 'Back to where you were before a link or a jump'),
          (forthKeys, 'Forward again'),
          ('Ctrl F', 'Find words in the file'),
          (nextKeys, 'The next place they were found; with Shift, the last'),
          if (mac) ('Ctrl E', 'Find the words that are selected'),
          (
            'Ctrl +  Ctrl −',
            'Larger or smaller; Ctrl and the wheel, or two fingers on a '
                'touchpad, do it about the pointer',
          ),
          ('Ctrl 0', 'Fit the page to the window’s width'),
          ('Ctrl 1', 'The size it has on paper'),
          ('Ctrl 9', 'All of the page'),
          (
            'Ctrl Shift L',
            'In the dark theme: pages dark, or in their colours',
          ),
          ('Ctrl D', 'Bookmark the page, or take its bookmark off'),
          (factsKeys, 'What is known about the file'),
        ],
      ),
      (
        'Changing a file',
        [
          ('F2', 'Switch between reading and editing'),
          ('Ctrl S', 'Save'),
          ('Ctrl Shift S', 'Save a copy'),
          ('Ctrl Z', 'Undo the last change'),
          (redoKeys, 'Put it back'),
          ('Alt Down', 'The next suggestion of an assistant (Alt Up: before)'),
          ('Ctrl Enter', 'Accept the suggestion that is shown'),
          (
            'Tab',
            'In a form: fill in what was typed, and go to the next field',
          ),
        ],
      ),
      (
        'Reading',
        [
          ('Drag', 'Select text; double-click selects a word'),
          ('Ctrl A', 'Select all the text of the file'),
          ('Ctrl C', 'Copy what is selected'),
          ('Esc', 'Let go of it; then close the find bar'),
        ],
      ),
      (
        'Comments and contents',
        [
          ('Ctrl Shift H', 'Highlight what is selected, or what you drag over'),
          ('Ctrl Shift U', 'Underline it'),
          ('Ctrl Shift X', 'Strike it out'),
          ('Ctrl Shift M', 'Comment on what is selected, or put a note'),
          ('Click', 'On a highlight or a note: read it and write in it'),
          ('Drag', 'Move a note'),
          ('Right click', 'Bookmark a place, or add it to the contents'),
          (
            'Ctrl Enter',
            'Done with the comment; Esc takes back what you wrote',
          ),
        ],
      ),
      (
        'Editing',
        [
          ('Click', 'Put the cursor in the text and type; or pick a picture'),
          ('Drag', 'Select text; Shift click selects up to there'),
          ('Double click', 'Select a word; a third click all of the paragraph'),
          ('Enter', 'Split the paragraph; at its end, start another one'),
          ('Ctrl K', 'Link what is selected, or change the link there'),
          ('Ctrl click', 'Follow a link'),
          ('Right click', 'Let a block continue in another one'),
          ('Ctrl B  Ctrl I', 'Bold, italic: what is selected, or all of it'),
          ('Ctrl Shift >', 'The next larger size (Ctrl Shift <: smaller)'),
          ('Up Down', 'Also from one paragraph to the next'),
          (
            mac ? 'Alt Up  Alt Down' : 'Ctrl Up  Ctrl Down',
            'By whole paragraphs',
          ),
          (
            mac ? 'Ctrl Left  Ctrl Right' : 'Home  End',
            'The start or the end of the line',
          ),
          ('Ctrl Enter', 'Keep what was typed'),
          ('Backspace', 'At a paragraph\'s start: join it with the one before'),
          ('Delete', 'At its end: join it with the one after'),
          ('Esc', 'Take back what was typed'),
        ],
      ),
      (
        'Moving and sizing, while editing',
        [
          ('Click', 'On the edge or the grip of a paragraph: pick all of it'),
          ('Drag', 'The edge or the grip moves it; the handles size it'),
          ('Shift click', 'Pick one more, or let it go'),
          ('Drag', 'Over empty paper: pick everything it goes round'),
          ('Ctrl A', 'Pick everything on the page'),
          ('Alt click', 'Pick one line; Alt drag moves it'),
          ('Shift drag', 'Move it level or straight down'),
          ('Ctrl drag', 'Move without lining up with the rest'),
          ('Arrow keys', 'Move what is picked a point (with Shift: ten)'),
          ('Alt arrows', 'Make it wider, narrower, longer or shorter'),
          ('Shift drag', 'Size a picture without keeping its shape'),
          ('Enter', 'Type in the paragraph that is picked'),
          (
            'Ctrl C  Ctrl X',
            'Copy or cut its words; Ctrl V puts words where you click',
          ),
          (
            mac ? 'Backspace' : 'Delete',
            mac
                ? 'Remove what is picked'
                : 'Remove what is picked (also Backspace)',
          ),
          ('Esc', 'Put back what you drag; let go of what is picked'),
        ],
      ),
    ];
  }

  /// The keys that are named in [words], as the system has them.
  static String _said(String words) => words.replaceAllMapped(
    RegExp(r'(Ctrl|Alt)( Shift)?( (Page Up|Up|[VK<]))?(?![a-z])'),
    (m) => keyName(m[0]!),
  );

  @override
  Widget build(BuildContext context) => PaperDialog(
    constraints: const BoxConstraints(maxWidth: 560),
    title: const Text('Keyboard shortcuts'),
    content: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (group, keys) in _keys()) ...[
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
                        child: Kbd(keyName(key)),
                      ),
                    ),
                    Expanded(child: Text(_said(what), style: context.body)),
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
