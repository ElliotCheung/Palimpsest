import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// Whether the keys are those of a Linux desktop, where they differ from
/// Windows.
bool get linuxKeys =>
    !AppKeys.mac && defaultTargetPlatform == TargetPlatform.linux;

/// [keys] as this system writes them. They are given as Windows has them,
/// `Ctrl Shift S`, and `Control` is a Mac's own Control key: a Mac writes
/// ⇧⌘S.
String keyName(String keys) {
  if (!AppKeys.mac) return keys;
  // Two spaces stand between two ways to do the same.
  return [for (final one in keys.split('  ')) _onMac(one)].join('  ');
}

String _onMac(String keys) {
  const signs = {'Control': '⌃', 'Alt': '⌥', 'Shift': '⇧', 'Ctrl': '⌘'};
  const names = {
    'Enter': 'Return',
    'Backspace': 'Delete',
    'Delete': 'Fn Delete',
    'Up': '↑',
    'Down': '↓',
    'Left': '←',
    'Right': '→',
  };
  final parts = keys.split(' ');
  final held = [
    for (final MapEntry(:key, :value) in signs.entries)
      if (parts.contains(key)) value,
  ].join();
  final rest = [
    for (final part in parts)
      if (!signs.containsKey(part)) names[part] ?? part,
  ].join(' ');
  return held.isEmpty || rest.length < 2 ? '$held$rest' : '$held $rest';
}

/// The key that puts back what was undone, as each system names it.
String get redoKeys => AppKeys.mac || linuxKeys ? 'Ctrl Shift Z' : 'Ctrl Y';

/// The key for the next place that was found; the one before has Shift too.
String get nextKeys => AppKeys.mac ? 'Ctrl G' : 'F3';

/// The keys that go a step back in what was looked at, and on again.
String get backKeys => AppKeys.mac ? 'Ctrl [' : 'Alt Left';
String get forthKeys => AppKeys.mac ? 'Ctrl ]' : 'Alt Right';

/// The key that asks for a page by its number.
String get goToPageKeys => AppKeys.mac
    ? 'Alt Ctrl G'
    : linuxKeys
    ? 'Ctrl L'
    : 'Ctrl Shift N';

/// The key that shows what is known about the file.
String get factsKeys => AppKeys.mac ? 'Ctrl I' : 'Alt Enter';

/// The ways the keys go through the pages.
enum Go {
  up,
  down,
  left,
  right,
  screenBack,
  screenOn,
  pageBack,
  pageOn,
  first,
  last,
}

/// Leaves the keys that a text field has for itself to the field that has the
/// focus. Without it the window's own keys come first, and Ctrl C, Ctrl Z or
/// Delete would go to the file while words are typed in a field beside it.
class FieldKeys extends StatelessWidget {
  final Widget child;
  const FieldKeys({super.key, required this.child});

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: {
      // Flutter knows only Ctrl Shift Z.
      if (!AppKeys.mac)
        const SingleActivator(LogicalKeyboardKey.keyY, control: true):
            const RedoTextIntent(SelectionChangedCause.keyboard),
      // Everything goes in as plain words.
      AppKeys.command(LogicalKeyboardKey.keyV, shift: true):
          const PasteTextIntent(SelectionChangedCause.keyboard),
    },
    child: DefaultTextEditingShortcuts(child: child),
  );
}

/// Whether the keys belong to a text field now.
bool get fieldHasKeys {
  final focus = FocusManager.instance.primaryFocus?.context;
  return focus != null &&
      (focus.widget is EditableText ||
          focus.findAncestorWidgetOfExactType<EditableText>() != null);
}

/// Gives [field] the keys once it is on screen. Its own `autofocus` does not:
/// it is passed over while something has the focus, and where nothing else has
/// it the window does, for its shortcuts.
void giveKeys(FocusNode field) =>
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (field.context?.mounted ?? false) field.requestFocus();
    });
