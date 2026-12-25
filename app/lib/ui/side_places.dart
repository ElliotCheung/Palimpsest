import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:paper_clay/glass.dart';
import 'package:paper_clay/lists.dart';
import 'package:paper_clay/tokens.dart';

import '../bookmarks.dart';
import '../session.dart';
import 'dialogs.dart';
import 'doc_page.dart' show DocActions, afterMenu;
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// A row of a list of places: its name, its page, and what can be done with
/// it from a right click or the button that shows while the pointer is on it.
class _PlaceRow extends StatefulWidget {
  final String name;
  final int page;
  final bool selected;

  /// How far in it stands, and whether what is under it shows; null when there
  /// is nothing.
  final int depth;
  final bool? open;

  /// Whether others of the list have something under them: all names start
  /// past the mark that opens it then.
  final bool nested;
  final VoidCallback? onOpen, onPressed;
  final List<MenuFlyoutItemBase> Function()? menu;
  const _PlaceRow({
    super.key,
    required this.name,
    required this.page,
    this.selected = false,
    this.depth = 0,
    this.open,
    this.nested = false,
    this.onOpen,
    this.onPressed,
    this.menu,
  });

  @override
  State<_PlaceRow> createState() => _PlaceRowState();
}

class _PlaceRowState extends State<_PlaceRow> {
  final _menu = FlyoutController();
  bool _over = false;

  @override
  void dispose() {
    _menu.dispose();
    super.dispose();
  }

  void _showMenu([Offset? at]) {
    final items = widget.menu?.call();
    if (items == null) return;
    unawaited(
      _menu.showFlyout<void>(
        position: at,
        placementMode: FlyoutPlacementMode.bottomRight,
        builder: (context) => paperMenu(context, items),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _over = true),
    onExit: (_) => setState(() => _over = false),
    child: GestureDetector(
      onSecondaryTapUp: (d) => _showMenu(d.globalPosition),
      child: Padding(
        padding: EdgeInsets.only(left: 12.0 * widget.depth.clamp(0, 5)),
        child: SideRow(
          widget.name,
          tooltip: widget.name.length > 30 ? widget.name : null,
          leading: widget.open == null
              ? (widget.nested ? const SizedBox.shrink() : null)
              : Semantics(
                  button: true,
                  label: widget.open! ? 'Close' : 'Open',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onOpen,
                    child: SizedBox(
                      width: 20,
                      height: 28,
                      child: Icon(
                        widget.open!
                            ? AppIcons.chevron_down
                            : AppIcons.chevron_right,
                        size: 12,
                        color: context.text2,
                      ),
                    ),
                  ),
                ),
          trailing: FlyoutTarget(
            controller: _menu,
            child: widget.menu != null && (_over || widget.selected)
                ? Tooltip(
                    message: 'More',
                    child: IconButton(
                      icon: const Icon(AppIcons.more, size: 16),
                      onPressed: _showMenu,
                    ),
                  )
                : widget.page < 0
                ? const SizedBox.shrink()
                : Text('${widget.page + 1}', style: context.fine),
          ),
          selected: widget.selected,
          onPressed: widget.onPressed,
        ),
      ),
    ),
  );
}

/// The file's own table of contents: goes along with the pages, and can be
/// added to and set in another order.
class ContentsPane extends StatefulWidget {
  final DocSession session;
  final DocActions actions;
  const ContentsPane({super.key, required this.session, required this.actions});

  @override
  State<ContentsPane> createState() => _ContentsPaneState();
}

class _ContentsPaneState extends State<ContentsPane> {
  DocSession get session => widget.session;

  @override
  void initState() {
    super.initState();
    unawaited(session.outline().then((_) {}, onError: (_) {}));
  }

  Future<void> _rename(OutlineItem item) async {
    final name = await showTextPrompt(
      context,
      title: 'Rename the entry',
      label: 'Its name in the contents',
      initial: item.title,
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    if (name.trim() == item.title.trim()) return;
    await attempt(context, () => session.renameEntry(item, name));
  }

  Future<void> _remove(OutlineItem item) async {
    final done = await attempt(context, () async {
      await session.removeEntry(item);
      return true;
    });
    if (done != true || !mounted) return;
    showToast(
      context,
      item.under == 0
          ? 'Removed “${item.title}” from the contents'
          : 'Removed “${item.title}” and the ${plural(item.under, 'entry', 'entries')} under it',
      actionLabel: 'Undo',
      onAction: widget.actions.undo,
    );
  }

  List<MenuFlyoutItemBase> _menuOf(OutlineItem item) {
    final ways = session.movesOf(item);
    MenuFlyoutItem way(EntryMove way, IconData icon, String words) =>
        MenuFlyoutItem(
          key: ValueKey('entry-${way.name}'),
          leading: Icon(icon, size: 16),
          text: Text(words),
          onPressed: () =>
              unawaited(attempt(context, () => session.moveEntry(item, way))),
        );
    return [
      MenuFlyoutItem(
        key: const ValueKey('entry-rename'),
        leading: const Icon(AppIcons.edit, size: 16),
        text: const Text('Rename…'),
        onPressed: () => afterMenu(() => _rename(item)),
      ),
      MenuFlyoutItem(
        key: const ValueKey('entry-here'),
        leading: const Icon(AppIcons.link, size: 16),
        text: const Text('Let it lead to the place in view'),
        onPressed: () => unawaited(
          attempt(context, () async {
            final at = session.place.value;
            final line = await session.lineFrom(at.page, at.top ? 0 : at.y);
            await session.leadEntry(item, at.page, line.y);
          }),
        ),
      ),
      if (ways.isNotEmpty) const MenuFlyoutSeparator(),
      if (ways.containsKey(EntryMove.up))
        way(EntryMove.up, AppIcons.up, 'Move up'),
      if (ways.containsKey(EntryMove.down))
        way(EntryMove.down, AppIcons.down, 'Move down'),
      if (ways.containsKey(EntryMove.inward))
        way(EntryMove.inward, AppIcons.chevron_right, 'Under the one before'),
      if (ways.containsKey(EntryMove.outward))
        way(EntryMove.outward, AppIcons.chevron_left, 'One level up'),
      const MenuFlyoutSeparator(),
      MenuFlyoutItem(
        key: const ValueKey('entry-remove'),
        leading: const Icon(AppIcons.delete, size: 16),
        text: Text(
          item.under == 0 ? 'Remove' : 'Remove, with what is under it',
        ),
        onPressed: () => unawaited(_remove(item)),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final outline = session.outlineNow;
    if (outline == null) return const SizedBox.shrink();
    final may = session.info.mayArrange;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (may)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: NewRow(
              'Add the place in view',
              key: const ValueKey('contents-add'),
              onPressed: () => unawaited(widget.actions.addEntry()),
            ),
          ),
        if (outline.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              may
                  ? 'This file has no table of contents of its own. Add '
                        'places to it here, or select a heading on a page and '
                        'right-click it. Other PDF readers show them too.'
                  : 'This file has no table of contents of its own.',
              style: context.caption,
            ),
          )
        else
          Expanded(
            child: ValueListenableBuilder(
              valueListenable: session.place,
              builder: (context, place, _) => _list(outline, place, may),
            ),
          ),
      ],
    );
  }

  Widget _list(List<OutlineItem> outline, PlaceInView place, bool may) {
    final rows = <(OutlineItem, int)>[];
    // The entry that the place in view is in; when what it stands under is
    // closed, that one.
    OutlineItem? here;
    void add(List<OutlineItem> items, int depth, {OutlineItem? closed}) {
      for (final item in items) {
        final shown = closed ?? item;
        if (closed == null) rows.add((item, depth));
        if (item.page >= 0 &&
            (item.page < place.page ||
                (item.page == place.page && item.y <= place.y + 4))) {
          here = shown;
        }
        add(
          item.children,
          depth + 1,
          closed:
              closed ??
              (session.closedEntries.contains(item.entry) ? item : null),
        );
      }
    }

    add(outline, 0);
    final nested = outline.any((o) => o.children.isNotEmpty);
    return SideList(
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final (item, depth) = rows[i];
        final open = !session.closedEntries.contains(item.entry);
        return _PlaceRow(
          key: ValueKey('entry-${item.entry > 0 ? item.entry : 'row$i'}'),
          name: item.title,
          page: item.page,
          depth: depth,
          selected: identical(item, here),
          open: item.children.isEmpty ? null : open,
          nested: nested,
          onOpen: () => setState(() {
            if (!session.closedEntries.remove(item.entry)) {
              session.closedEntries.add(item.entry);
            }
          }),
          onPressed: item.page < 0
              ? null
              : () => session.goTo(item.page, y: item.y),
          menu: may && item.entry > 0 ? () => _menuOf(item) : null,
        );
      },
    );
  }
}

/// The places the person bookmarked in the file. They are not in the file.
class BookmarksPane extends StatefulWidget {
  final DocSession session;
  final DocActions actions;
  const BookmarksPane({
    super.key,
    required this.session,
    required this.actions,
  });

  @override
  State<BookmarksPane> createState() => _BookmarksPaneState();
}

class _BookmarksPaneState extends State<BookmarksPane> {
  DocSession get session => widget.session;

  Future<void> _rename(Bookmark mark) async {
    final name = await showTextPrompt(
      context,
      title: 'Rename the bookmark',
      label: 'Its name',
      initial: mark.name,
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    session.bookmarks = [
      for (final m in session.bookmarks)
        identical(m, mark) ? Bookmark(m.page, name.trim(), m.y) : m,
    ];
  }

  void _remove(Bookmark mark) {
    final had = session.bookmarks;
    session.bookmarks = [
      for (final m in had)
        if (!identical(m, mark)) m,
    ];
    showToast(
      context,
      'Removed the bookmark',
      actionLabel: 'Put back',
      onAction: () {
        if (!session.disposed) session.bookmarks = had;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final marks = session.bookmarks;
    final marked = session.pageMark(session.page) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: marked
              ? SideRow(
                  'Page ${session.page + 1} is bookmarked',
                  icon: AppIcons.bookmark,
                  color: context.text2,
                )
              : NewRow(
                  'Bookmark page ${session.page + 1}',
                  key: const ValueKey('bookmarks-add'),
                  onPressed: () => session.toggleBookmark(session.page),
                ),
        ),
        if (marks.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Bookmark a page to find it again, or select words and '
              'right-click them to bookmark that place. Bookmarks are yours: '
              'they stay on this computer and are not written in the file.',
              style: context.caption,
            ),
          )
        else
          Expanded(
            child: SideList(
              itemCount: marks.length,
              itemBuilder: (context, i) {
                final m = marks[i];
                return _PlaceRow(
                  key: ValueKey('bookmark-$i'),
                  name: m.name,
                  page: m.page,
                  onPressed: () => session.goTo(m.page, y: m.y),
                  menu: () => [
                    MenuFlyoutItem(
                      key: const ValueKey('bookmark-rename'),
                      leading: const Icon(AppIcons.edit, size: 16),
                      text: const Text('Rename…'),
                      onPressed: () => afterMenu(() => _rename(m)),
                    ),
                    MenuFlyoutItem(
                      key: const ValueKey('bookmark-remove'),
                      leading: const Icon(AppIcons.delete, size: 16),
                      text: const Text('Remove'),
                      onPressed: () => _remove(m),
                    ),
                  ],
                );
              },
            ),
          ),
      ],
    );
  }
}
