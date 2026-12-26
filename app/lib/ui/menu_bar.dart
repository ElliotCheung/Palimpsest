/// The menu bar at the head of a Mac's screen: every program there has one, and
/// people look in it for what a program can do. Windows and Linux have none;
/// there the bar over the pages and the search (Ctrl K) hold the same.
library;

import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as p;

import '../desktop.dart';
import '../host.dart';
import '../session.dart';
import '../view_state.dart';
import 'doc_page.dart' show DocActions, afterMenu;
import 'keys.dart';
import 'side_panes.dart' show listsExtracted;

/// Where the guide is, for the Help menu.
const guideAddress =
    'https://github.com/ElliotCheung/Palimpsest/blob/main/docs/guide.md';

/// What the menu bar goes by.
class MacMenuState {
  final DocSession? session;
  final ViewState view;
  final List<String> recent;

  /// Whether nothing stands over the window. Under a question the menus offer
  /// nothing that would go on behind it.
  final bool front;

  /// Whether the theme is dark, and the pages with it.
  final bool dark, darkPages;
  const MacMenuState({
    required this.session,
    required this.view,
    required this.recent,
    required this.front,
    required this.dark,
    required this.darkPages,
  });
}

/// What the menus do beside [DocActions]. The shell owns each, so that a menu,
/// a button and a key do the same.
class MacMenuActions {
  final DocActions doc;
  final VoidCallback open, forgetRecent, reveal, settings, shortcuts, search;
  final ValueChanged<String> openRecent;
  final VoidCallback toggleSidebar, find, findSelected, goToPage;
  final VoidCallback cut, paste, remove, selectAll;
  final VoidCallback actualSize, paper;
  final void Function(int by) nextHit;
  final ValueChanged<double> zoomBy;
  const MacMenuActions({
    required this.doc,
    required this.open,
    required this.openRecent,
    required this.forgetRecent,
    required this.reveal,
    required this.settings,
    required this.shortcuts,
    required this.search,
    required this.toggleSidebar,
    required this.cut,
    required this.paste,
    required this.remove,
    required this.selectAll,
    required this.find,
    required this.nextHit,
    required this.findSelected,
    required this.goToPage,
    required this.actualSize,
    required this.zoomBy,
    required this.paper,
  });
}

/// The menus as they are now: File, Edit and View where every Mac program has
/// them, what changes a file or is put into it under Tools, and the way through
/// it under Go.
List<MenuEntry> macMenus(MacMenuState now, MacMenuActions act) {
  final session = now.session, view = now.view;
  final front = now.front;
  final open = front && session != null && !session.locked;
  final info = session?.info;
  final change = open && (info?.mayChange ?? false);
  final comment = open && (info?.mayComment ?? false);
  // While words are typed in a field, these are the field's.
  final field = fieldHasKeys;
  final picked = session?.picked;

  /// Does [intent] in the field that has the keys, or [other] without one.
  VoidCallback either(Intent intent, VoidCallback other) => () {
    final at = FocusManager.instance.primaryFocus?.context;
    fieldHasKeys && at != null ? Actions.maybeInvoke(at, intent) : other();
  };
  MenuEntry item(
    String id,
    String title,
    VoidCallback run, {
    String? keys,
    bool when = true,
    bool checked = false,
  }) => MenuEntry(
    id,
    title,
    keys: keys,
    enabled: when,
    checked: checked,
    onRun: run,
  );
  void later(Future<void> Function() run) => unawaited(run());

  return [
    MenuEntry.menu('Palimpsest', [
      const MenuEntry.system('about', 'About Palimpsest'),
      MenuEntry.line,
      item('settings', 'Settings…', act.settings, keys: 'Ctrl ,', when: front),
      MenuEntry.line,
      const MenuEntry.system('services', 'Services'),
      MenuEntry.line,
      const MenuEntry.system('hide', 'Hide Palimpsest'),
      const MenuEntry.system('hideOthers', 'Hide Others'),
      const MenuEntry.system('showAll', 'Show All'),
      MenuEntry.line,
      const MenuEntry.system('quit', 'Quit Palimpsest'),
    ]),
    MenuEntry.menu('File', [
      item('open', 'Open…', act.open, keys: 'Ctrl O', when: front),
      MenuEntry.menu('Open Recent', [
        for (final (i, file) in now.recent.indexed)
          item(
            'recent-$i',
            p.basename(file),
            () => act.openRecent(file),
            when: front,
          ),
        if (now.recent.isNotEmpty) MenuEntry.line,
        item(
          'recent-clear',
          'Clear Menu',
          act.forgetRecent,
          when: front && now.recent.isNotEmpty,
        ),
      ]),
      MenuEntry.line,
      // With no file open the system closes the window.
      session == null
          ? const MenuEntry.system('close', 'Close')
          : item(
              'close',
              'Close',
              () => later(act.doc.close),
              keys: 'Ctrl W',
              when: front,
            ),
      item(
        'save',
        'Save',
        () => later(act.doc.save),
        keys: 'Ctrl S',
        when: open && session.changed,
      ),
      item(
        'save-copy',
        'Save a Copy…',
        () => later(act.doc.saveCopy),
        keys: 'Ctrl Shift S',
        when: open,
      ),
      item(
        'save-protected',
        'Save with Other Protection…',
        () => later(act.doc.saveProtected),
        when: open,
      ),
      MenuEntry.line,
      item(
        'reveal',
        showInFolderWords,
        act.reveal,
        when: front && session != null,
      ),
      item('facts', 'File Facts', act.doc.facts, keys: factsKeys, when: open),
    ]),
    MenuEntry.menu('Edit', [
      item(
        'undo',
        'Undo',
        either(
          const UndoTextIntent(SelectionChangedCause.keyboard),
          () => later(act.doc.undo),
        ),
        keys: 'Ctrl Z',
        when: field || open && session.canUndo,
      ),
      item(
        'redo',
        'Redo',
        either(
          const RedoTextIntent(SelectionChangedCause.keyboard),
          () => later(act.doc.redo),
        ),
        keys: 'Ctrl Shift Z',
        when: field || open && session.canRedo,
      ),
      MenuEntry.line,
      item(
        'cut',
        'Cut',
        either(
          const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
          act.cut,
        ),
        keys: 'Ctrl X',
        when: field || change && session.tool == Tool.edit && picked != null,
      ),
      item(
        'copy',
        'Copy',
        either(CopySelectionTextIntent.copy, act.doc.copy),
        keys: 'Ctrl C',
        when: field || open && picked != null,
      ),
      item(
        'paste',
        'Paste',
        either(
          const PasteTextIntent(SelectionChangedCause.keyboard),
          act.paste,
        ),
        keys: 'Ctrl V',
        when: field || change && session.tool == Tool.edit,
      ),
      item(
        'delete',
        'Delete',
        either(const DeleteCharacterIntent(forward: true), act.remove),
        when: field || open && picked != null && picked is! PickedText,
      ),
      item(
        'select-all',
        'Select All',
        either(
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
          act.selectAll,
        ),
        keys: 'Ctrl A',
        when: field || open,
      ),
      item(
        'deselect',
        'Deselect All',
        () => session?.pick(null),
        keys: 'Ctrl Shift A',
        when: open && picked != null,
      ),
      MenuEntry.line,
      MenuEntry.menu('Find', [
        item('find', 'Find…', act.find, keys: 'Ctrl F', when: open),
        item(
          'find-next',
          'Find Next',
          () => act.nextHit(1),
          keys: 'Ctrl G',
          when: open,
        ),
        item(
          'find-previous',
          'Find Previous',
          () => act.nextHit(-1),
          keys: 'Ctrl Shift G',
          when: open,
        ),
        item(
          'find-selected',
          'Use Selection for Find',
          act.findSelected,
          keys: 'Ctrl E',
          when: open && picked is PickedText,
        ),
      ]),
    ]),
    MenuEntry.menu('View', [
      item(
        'sidebar',
        view.sidebarOpen ? 'Hide Sidebar' : 'Show Sidebar',
        act.toggleSidebar,
        keys: 'Control Ctrl S',
        when: front,
      ),
      for (final (side, name) in [
        (SideView.pages, 'Pages'),
        (SideView.contents, 'Contents'),
        (SideView.bookmarks, 'Bookmarks'),
        (SideView.comments, 'Comments'),
        (SideView.changes, 'Changes'),
        if (session != null && listsExtracted(session, view))
          (SideView.extracted, 'Extracted'),
      ])
        item(
          'side-${side.name}',
          name,
          () {
            view.sidebarOpen = true;
            view.view = side;
          },
          when: open,
          checked: open && view.sidebarOpen && view.view == side,
        ),
      MenuEntry.line,
      item(
        'size-paper',
        'Actual Size',
        act.actualSize,
        keys: 'Ctrl 1',
        when: open,
      ),
      item(
        'size-width',
        'Fit Width',
        view.fit,
        keys: 'Ctrl 0',
        when: open,
        checked: open && view.fitWidth,
      ),
      item(
        'size-page',
        'Fit Page',
        view.fitAll,
        keys: 'Ctrl 9',
        when: open,
        checked: open && view.fitPage,
      ),
      item(
        'larger',
        'Zoom In',
        () => act.zoomBy(1.2),
        keys: 'Ctrl +',
        when: open,
      ),
      item(
        'smaller',
        'Zoom Out',
        () => act.zoomBy(1 / 1.2),
        keys: 'Ctrl −',
        when: open,
      ),
      if (now.dark) ...[
        MenuEntry.line,
        item(
          'paper',
          'Dark Pages',
          act.paper,
          keys: 'Ctrl Shift L',
          when: open,
          checked: now.darkPages,
        ),
      ],
      MenuEntry.line,
      const MenuEntry.system('fullScreen', 'Enter Full Screen'),
    ]),
    MenuEntry.menu('Tools', [
      item(
        'edit',
        'Edit Text and Pictures',
        () => session!.tool = session.tool == Tool.read ? Tool.edit : Tool.read,
        keys: 'F2',
        when: open,
        checked: open && session.tool == Tool.edit,
      ),
      MenuEntry.line,
      item(
        'add-text',
        'Add Text',
        () => session!.placing = const PlacingText(),
        when: change,
      ),
      item(
        'add-picture',
        'Add Picture…',
        () => later(act.doc.insertPicture),
        when: change,
      ),
      item(
        'add-signature',
        'Add Signature…',
        () => later(act.doc.insertSignature),
        when: change,
      ),
      MenuEntry.line,
      for (final (kind, name, keys) in const [
        ('highlight', 'Highlight', 'Ctrl Shift H'),
        ('underline', 'Underline', 'Ctrl Shift U'),
        ('strike', 'Strike Out', 'Ctrl Shift X'),
      ])
        item(
          kind,
          name,
          () => unawaited(act.doc.mark(kind)),
          keys: keys,
          when: comment,
        ),
      item(
        'note',
        'Add Note',
        act.doc.note,
        keys: 'Ctrl Shift M',
        when: comment,
      ),
      MenuEntry.line,
      item(
        'entry',
        'Add to the Contents…',
        () => afterMenu(act.doc.addEntry),
        when: open && (info?.mayArrange ?? false),
      ),
    ]),
    MenuEntry.menu('Go', [
      item(
        'next-page',
        'Next Page',
        () => view.go?.call(Go.pageOn),
        keys: 'Alt Down',
        when: open,
      ),
      item(
        'previous-page',
        'Previous Page',
        () => view.go?.call(Go.pageBack),
        keys: 'Alt Up',
        when: open,
      ),
      item(
        'first-page',
        'Start of the File',
        () => view.go?.call(Go.first),
        keys: 'Ctrl Up',
        when: open,
      ),
      item(
        'last-page',
        'End of the File',
        () => view.go?.call(Go.last),
        keys: 'Ctrl Down',
        when: open,
      ),
      item(
        'go-to-page',
        'Go to Page…',
        act.goToPage,
        keys: goToPageKeys,
        when: open,
      ),
      MenuEntry.line,
      item(
        'back',
        'Back',
        () => session?.goBack(),
        keys: backKeys,
        when: open && session.canGoBack,
      ),
      item(
        'forward',
        'Forward',
        () => session?.goForth(),
        keys: forthKeys,
        when: open && session.canGoForth,
      ),
      MenuEntry.line,
      item(
        'bookmark',
        open && session.pageMark(session.page) != null
            ? 'Remove the Bookmark'
            : 'Bookmark This Page',
        act.doc.bookmark,
        keys: 'Ctrl D',
        when: open,
      ),
      item('search', 'Search…', act.search, keys: 'Ctrl K', when: front),
    ]),
    const MenuEntry.menu('Window', [
      MenuEntry.system('minimize', 'Minimize'),
      MenuEntry.system('zoom', 'Zoom'),
      MenuEntry.line,
      MenuEntry.system('allToFront', 'Bring All to Front'),
    ], system: 'window'),
    MenuEntry.menu('Help', [
      item(
        'guide',
        'Palimpsest Guide',
        () => unawaited(openAddress(guideAddress)),
      ),
      item(
        'shortcuts',
        'Keyboard Shortcuts',
        act.shortcuts,
        keys: 'Ctrl ?',
        when: front,
      ),
    ], system: 'help'),
  ];
}
