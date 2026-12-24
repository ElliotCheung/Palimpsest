import 'package:fluent_ui/fluent_ui.dart';

import '../agent/bridge.dart';
import '../app_settings.dart';
import 'assistant.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// Settings, over whatever is open: appearance, assistants, and what Palimpsest
/// does with your files.
Future<void> showPalimpsestSettings(
  BuildContext context, {
  required AppSettings settings,
  AgentBridge? bridge,
  int initial = 0,
}) => showSettingsDialog(
  context,
  initial: initial,
  panes: [
    SettingsPane(
      label: 'Appearance',
      icon: AppIcons.view,
      builder: (context) => ListenableBuilder(
        listenable: settings,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingRow(
              title: 'Theme',
              control: ComboBox<ThemeChoice>(
                value: settings.theme,
                items: const [
                  ComboBoxItem(
                    value: ThemeChoice.system,
                    child: Text('Use Windows setting'),
                  ),
                  ComboBoxItem(value: ThemeChoice.light, child: Text('Light')),
                  ComboBoxItem(value: ThemeChoice.dark, child: Text('Dark')),
                ],
                onChanged: (v) => settings.theme = v ?? ThemeChoice.system,
              ),
            ),
            SettingRow(
              title: 'Dark pages in the dark theme',
              description:
                  'Shows pages with light words on dark paper. Photographs keep '
                  'their colours, and so does the file: what you save or export '
                  'is not changed.',
              last: true,
              control: ToggleSwitch(
                key: const ValueKey('dark-pages'),
                checked: settings.darkPages,
                onChanged: (on) => settings.darkPages = on,
              ),
            ),
          ],
        ),
      ),
    ),
    SettingsPane(
      label: 'Comments',
      icon: AppIcons.comment,
      builder: (context) => SettingRow(
        title: 'Your name on comments',
        description:
            'Written in the file with each comment you make from now on, for '
            'whoever reads it. Leave it empty to write none.',
        last: true,
        control: SizedBox(width: 200, child: _AuthorField(settings: settings)),
      ),
    ),
    SettingsPane(
      label: 'Assistants',
      icon: AppIcons.robot,
      description:
          'An assistant such as Claude Code can read the open file through '
          'Palimpsest, take tables and texts out of it, and suggest changes. Each '
          'suggestion waits for you, and an assistant can only save a copy beside '
          'the original.',
      builder: (context) =>
          AssistantSettings(settings: settings, bridge: bridge),
    ),
    SettingsPane(
      label: 'About',
      icon: AppIcons.info,
      builder: (context) => const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingRow(
            title: 'Your files stay on this computer',
            description:
                'Palimpsest opens, changes and saves files here and sends '
                'nothing anywhere. A file is written only when you save.',
          ),
          SettingRow(
            title: 'Bookmarks are yours',
            description:
                'They are kept beside the settings on this computer and not '
                'in the file, so they do not go along when you pass it on.',
          ),
          SettingRow(
            title: 'Passwords are not kept',
            description:
                'A password you type opens that file in this window and is '
                'forgotten when the file closes.',
          ),
          SettingRow(
            title: 'Reading and drawing PDF',
            description:
                'Palimpsest reads, draws and writes PDF with MuPDF, by Artifex '
                'Software, used under the GNU Affero General Public License.',
            last: true,
          ),
        ],
      ),
    ),
  ],
);

class _AuthorField extends StatefulWidget {
  final AppSettings settings;
  const _AuthorField({required this.settings});

  @override
  State<_AuthorField> createState() => _AuthorFieldState();
}

class _AuthorFieldState extends State<_AuthorField> {
  late final _name = TextEditingController(text: widget.settings.author);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextBox(
    key: const ValueKey('settings-author'),
    controller: _name,
    placeholder: 'No name',
    decoration: fieldBox(context),
    foregroundDecoration: fieldEdge,
    onChanged: (v) => widget.settings.author = v,
  );
}
