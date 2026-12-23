import 'package:fluent_ui/fluent_ui.dart';

import '../agent/bridge.dart';
import '../app_settings.dart';
import 'assistant.dart';
import 'theme.dart';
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
        builder: (context, _) => SettingRow(
          title: 'Theme',
          description: 'Pages stay on paper white in either theme.',
          last: true,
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
      ),
    ),
    SettingsPane(
      label: 'Assistants',
      icon: AppIcons.robot,
      description:
          'An assistant such as Claude Code can read the open file through '
          'Palimpsest and suggest changes. Each suggestion waits for you, and an '
          'assistant can only save a copy beside the original.',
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
