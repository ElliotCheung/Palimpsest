import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart'
    show kBackMouseButton, kForwardMouseButton;
import 'package:flutter/services.dart';
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import '../agent/bridge.dart';
import '../app_settings.dart';
import '../bookmarks.dart';
import '../desktop.dart';
import '../engine.dart';
import '../findings.dart';
import '../host.dart';
import '../session.dart';
import '../view_state.dart';
import 'assistant.dart';
import 'dialogs.dart';
import 'doc_page.dart';
import 'drop_place.dart';
import 'findings.dart';
import 'keys.dart';
import 'menu_bar.dart';
import 'page_images.dart';
import 'pointers.dart';
import 'review.dart';
import 'settings_page.dart';
import 'side_panes.dart';
import 'signature.dart';
import 'start_page.dart';
import 'theme.dart';
import 'widgets/common.dart';

const _mark = AssetImage('images/mark.png');

const _pdf = ('PDF', '*.pdf');
const _pictures = ('Pictures', '*.png;*.jpg;*.jpeg');

/// The window: a sidebar that says where you are and what is waiting, and
/// beside it the start page or the open file.
class AppShell extends StatefulWidget {
  /// A file named on the command line.
  final String? initialFile;
  final AppSettings settings;
  final Engine engine;

  /// The assistant connection, told which file is open.
  final AgentBridge? bridge;

  /// The window as the system has it: its title, its place, its menu bar.
  final Desktop? desktop;

  const AppShell({
    super.key,
    this.initialFile,
    required this.settings,
    required this.engine,
    this.bridge,
    this.desktop,
  });

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell> {
  final _view = ViewState();
  DocSession? _session;
  PageImages? _images, _thumbs;
  ({String title, String? help, String? details})? _problem;

  /// The name of the file that is being opened, while it is.
  String? _opening;

  /// The open file, if one is open (tests).
  DocSession? get session => _session;

  /// Asked before the window closes: changes that are not saved would be
  /// lost with it.
  late final _lifecycle = AppLifecycleListener(onExitRequested: _exitRequested);

  Future<AppExitResponse> _exitRequested() async {
    final session = _session;
    if (session == null || !session.changed) return AppExitResponse.exit;
    final answer = await askToSave(context, session.name);
    if (answer == Leave.stay) return AppExitResponse.cancel;
    if (answer == Leave.discard) return AppExitResponse.exit;
    try {
      await session.save();
      return AppExitResponse.exit;
    } catch (e) {
      if (mounted) refused(context, e);
      return AppExitResponse.cancel;
    }
  }

  @override
  void initState() {
    super.initState();
    _lifecycle;
    widget.bridge?.opener = _openForAssistant;
    final initial = widget.initialFile;
    if (initial != null) unawaited(_open(initial));
    if (widget.desktop case final desktop?) {
      desktop
        ..onOpen = _openFromSystem
        ..onDrop = _dropped;
      widget.settings.addListener(_tellRecent);
      _view.addListener(_tellMenus);
      FocusManager.instance.addListener(_tellMenus);
      _tellTitle();
      _tellRecent();
      unawaited(desktop.ready());
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    if (widget.desktop case final desktop?) {
      desktop
        ..onOpen = null
        ..onDrop = null;
      widget.settings.removeListener(_tellRecent);
      _view.removeListener(_tellMenus);
      FocusManager.instance.removeListener(_tellMenus);
    }
    if (widget.bridge?.opener == _openForAssistant) {
      widget.bridge?.opener = null;
    }
    widget.bridge?.session = null;
    _images?.dispose();
    _thumbs?.dispose();
    _session?.dispose();
    _view.dispose();
    _inside.dispose();
    super.dispose();
  }

  void _setSession(DocSession? session) {
    final old = _session;
    final oldImages = _images, oldThumbs = _thumbs;
    old?.unplaced.removeListener(_unplaced);
    session?.unplaced.addListener(_unplaced);
    old?.removeListener(_tellSystem);
    session?.addListener(_tellSystem);
    _session = session;
    _tellSystem();
    _images = session == null ? null : PageImages(session);
    _thumbs = session == null
        ? null
        : PageImages(session, keep: 60, maxPixels: 4e5);
    widget.bridge?.session = session;
    _view.anotherFile();
    oldImages?.dispose();
    oldThumbs?.dispose();
    old?.dispose();
  }

  // -------------------------------------------------------------------
  // The window as the system has it.

  void _tellSystem() {
    _tellTitle();
    _tellMenus();
  }

  void _tellTitle() {
    final session = _session;
    widget.desktop?.title(
      WindowTitle(session?.path, changed: session?.changed ?? false),
    );
  }

  void _tellRecent() {
    widget.desktop?.recent(widget.settings.recent);
    _tellMenus();
  }

  bool _menusDue = false;

  /// A Mac's menu bar says what can be done now. Much changes it, often
  /// several things at once: it is told once, when they have.
  void _tellMenus() {
    final desktop = widget.desktop;
    if (desktop == null || !AppKeys.mac || _menusDue) return;
    _menusDue = true;
    scheduleMicrotask(() {
      _menusDue = false;
      if (mounted) desktop.menus(_menuBar());
    });
  }

  /// Whether nothing stands over the window: no question, no menu.
  bool _front = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final front = ModalRoute.isCurrentOf(context) ?? true;
    if (front != _front) _tellMenus();
    _front = front;
    _tellMenus();
  }

  /// The system asks for [files] to be opened, which on a Mac it asks of the
  /// program that runs: a double click in Finder, a file let go on the Dock.
  /// The first one opens here when nothing is open, any other in a window of
  /// its own, as it does by itself on Windows and Linux.
  void _openFromSystem(List<String> files) {
    final open = _session?.path;
    var here = open == null && _opening == null && _front;
    for (final file in files) {
      if (here) {
        here = false;
        unawaited(_open(file));
      } else if (open == null || !p.equals(open, file)) {
        widget.desktop?.openBeside(file);
      }
    }
  }

  static bool _isPicture(String file) =>
      const {'.png', '.jpg', '.jpeg'}.contains(p.extension(file).toLowerCase());

  /// Files that were let go over the window: a PDF is opened, and a picture
  /// put on the page where it was let go.
  Future<void> _dropped(List<String> files, Offset at) async {
    // Not under a question that waits for its answer.
    if (files.isEmpty || !_front || _opening != null) return;
    final session = _session;
    final file = files.first;
    if (_isPicture(file) && session != null && !session.locked) {
      if (!session.info.mayChange) {
        notify(
          context,
          'The owner of this file does not allow changes to it',
          message: 'With the owner password (under File facts) you can.',
          severity: InfoBarSeverity.warning,
        );
        return;
      }
      session.tool = Tool.edit;
      if (_view.pageAt?.call(at) case (final page, final x, final y)) {
        await attempt(
          context,
          () => session.putPicture(page, file, x: x, y: y),
        );
      } else {
        // Beside the pages: the next click says where.
        session.placing = PlacingPicture(file);
      }
      return;
    }
    final pdf = files.firstWhere(
      (f) => p.extension(f).toLowerCase() == '.pdf',
      orElse: () => file,
    );
    await _open(pdf);
    if (mounted && files.length > 1 && _session?.path == pdf) {
      notify(
        context,
        'A window shows one file: ${p.basename(pdf)} was opened',
        message: 'Drop the others one at a time.',
      );
    }
  }

  /// The buttons many mice have at the side, as in a browser.
  void _sideButtons(PointerDownEvent event) {
    final session = _session;
    if (session == null || session.locked || !_front) return;
    if (event.buttons & kBackMouseButton != 0) session.goBack();
    if (event.buttons & kForwardMouseButton != 0) session.goForth();
  }

  /// Whether this window goes to the full screen by itself. A Mac's does by
  /// its green button and its menu.
  bool get _fills => widget.desktop != null && !AppKeys.mac;

  void _fullScreen() => widget.desktop?.toggleFullScreen();

  void _showInFolder() {
    final session = _session;
    if (session != null) widget.desktop?.reveal(session.path);
  }

  /// A typing ended by itself with words the page did not take.
  void _unplaced() {
    final session = _session;
    final typed = session?.unplaced.value;
    if (session == null || typed == null) return;
    session.unplaced.value = null;
    if (!mounted) return;
    if (_saving) {
      // The save says it, with what it has to say of itself.
      _missing = typed.trouble;
      return;
    }
    notify(
      context,
      'Not all of it is on the page',
      message: typed.trouble,
      severity: InfoBarSeverity.warning,
    );
  }

  bool _saving = false;
  String? _missing;

  /// Runs a save. A typing it ends with words the page did not take is told
  /// with the save ([_wrote]), not in a message the next one would cover.
  /// Where the file itself cannot be written, [copy] is offered.
  Future<String?> _write(
    Future<String> Function() save, {
    Future<void> Function()? copy,
  }) async {
    _saving = true;
    _missing = null;
    try {
      return await save();
    } catch (e) {
      if (!mounted) return null;
      if (copy == null || e is! EngineError || e.code != 'write') {
        refused(context, e);
        return null;
      }
      showMessage(
        context,
        duration: const Duration(seconds: 20),
        builder: (context, close) => InfoBar(
          title: const Text('The file could not be saved'),
          content: Text(e.message),
          severity: InfoBarSeverity.warning,
          onClose: close,
          action: Button(
            key: const ValueKey('save-copy-instead'),
            onPressed: () {
              close();
              unawaited(copy());
            },
            child: const Text('Save a copy…'),
          ),
        ),
      );
      return null;
    } finally {
      _saving = false;
    }
  }

  /// Says that a file was written, in [words].
  void _wrote(String words) {
    final missing = _missing;
    _missing = null;
    if (missing == null) {
      showToast(context, words);
      return;
    }
    notify(
      context,
      '$words, but not all that was typed is on the page',
      message: missing,
      severity: InfoBarSeverity.warning,
    );
  }

  // -------------------------------------------------------------------
  // Opening, closing, saving.

  /// Whether the open file can be left: asks about changes that are not
  /// saved, and saves them if the person says so.
  Future<bool> _mayLeave() async {
    final session = _session;
    if (session == null || !session.changed) return true;
    switch (await askToSave(context, session.name)) {
      case Leave.stay:
        return false;
      case Leave.discard:
        return true;
      case Leave.save:
        return await attempt(context, () async {
              await session.save();
              return true;
            }) ??
            false;
    }
  }

  Future<void> _choose() async {
    final files = await attempt(
      context,
      () => widget.engine.pick('open', title: 'Open a PDF', filters: [_pdf]),
    );
    if (files == null || files.isEmpty || !mounted) return;
    await _open(files.first);
  }

  /// Opens [path] in place of whatever is open.
  Future<void> _open(String path) async {
    if (_opening != null) return;
    if (!await _mayLeave() || !mounted) return;
    try {
      await _openNow(path);
    } catch (e) {
      if (!mounted) return;
      final problem = _problemOf(path, e);
      setState(() => _problem = problem);
      // The start page shows it; over an open file it is said here.
      if (_session != null) {
        notify(
          context,
          problem.title,
          message: problem.help,
          severity: InfoBarSeverity.warning,
        );
      }
    }
  }

  static ({String title, String? help, String? details}) _problemOf(
    String path,
    Object e,
  ) => switch (e) {
    EngineError(code: 'not-pdf') => (
      title: '${p.basename(path)} is not a PDF',
      help: 'Palimpsest opens PDF files. This one is something else.',
      details: path,
    ),
    _ => (
      title: '${p.basename(path)} could not be opened',
      help:
          'The file may have moved, or it is damaged beyond what Palimpsest can '
          'repair. The details say what was read.',
      details: '$path\n$e',
    ),
  };

  Future<void> _openNow(String path) async {
    setState(() {
      _opening = p.basename(path);
      _problem = null;
    });
    final DocSession session;
    try {
      session = await DocSession.open(
        widget.engine,
        path,
        bookmarks: widget.settings.bookmarks,
      );
      session.author = widget.settings.author;
    } finally {
      if (mounted) setState(() => _opening = null);
    }
    if (!mounted) {
      session.dispose();
      return;
    }
    widget.settings.opened(path);
    setState(() {
      _setSession(session);
      _view.view = SideView.pages;
      _view.findOpen = false;
    });
    final info = session.info;
    if (info.repaired) {
      notify(
        context,
        'This file was damaged, and Palimpsest repaired what it could read',
        message:
            'Look it over before you rely on it. Saving writes a clean copy.',
        severity: InfoBarSeverity.warning,
      );
    } else if (info.xfa) {
      notify(
        context,
        'This form is of a kind Palimpsest shows but cannot fill in',
        message: 'It is an XFA form, which only some programs can fill in.',
      );
    }
  }

  /// An assistant asked for [path] to be opened here.
  Future<void> _openForAssistant(String path) async {
    if (!mounted) throw const Refused('This window is closing.');
    if (_opening != null) {
      throw const Refused('Another file is being opened. Try again shortly.');
    }
    if (_session?.changed ?? false) {
      throw Refused(
        '${_session!.name} has changes that are not saved. The person saves or closes it first; nothing was opened.',
      );
    }
    if (!p.isAbsolute(path) || !File(path).existsSync()) {
      throw const Refused(
        'There is no file at that path. Give the full path of a PDF on this computer.',
      );
    }
    try {
      await _openNow(path);
    } on EngineError catch (e) {
      throw Refused(e.message);
    }
  }

  Future<void> _close() async {
    if (_session == null) return;
    if (!await _mayLeave() || !mounted) return;
    setState(() => _setSession(null));
  }

  Future<void> _save() async {
    final session = _session;
    if (session == null || session.locked) return;
    if (!session.changed) {
      notify(context, 'Nothing has changed since the file was saved');
      return;
    }
    final path = await _write(session.save, copy: _saveCopy);
    if (path != null && mounted) _wrote('Saved ${p.basename(path)}');
  }

  Future<String?> _pickTarget(DocSession session, String suggested) async {
    final files = await attempt(
      context,
      () => widget.engine.pick(
        'save',
        title: 'Save as',
        filters: [_pdf],
        folder: p.dirname(session.path),
        name: suggested,
        extension: 'pdf',
      ),
    );
    return files == null || files.isEmpty ? null : files.first;
  }

  Future<void> _saveCopy() async {
    final session = _session;
    if (session == null || session.locked) return;
    final target = await _pickTarget(
      session,
      '${p.basenameWithoutExtension(session.path)} (copy).pdf',
    );
    if (target == null || !mounted) return;
    if (p.equals(target, session.path)) {
      // The file itself: that is a plain save.
      return _save();
    }
    final path = await _write(() => session.saveCopy(target));
    if (path != null && mounted) _wrote('Saved a copy: ${p.basename(path)}');
  }

  Future<void> _saveProtected() async {
    final session = _session;
    if (session == null || session.locked) return;
    final choice = await askProtection(context, session.info);
    if (choice == null || !mounted) return;
    final target = await _pickTarget(session, session.name);
    if (target == null || !mounted) return;
    final path = await _write(
      () => session.save(
        to: target,
        protect: choice.protect,
        password: choice.password,
      ),
    );
    if (path != null && mounted) {
      _wrote(switch (choice.protect) {
        'none' => 'Saved ${p.basename(path)} without protection',
        'password' => 'Saved ${p.basename(path)} with its new password',
        _ => 'Saved ${p.basename(path)}',
      });
    }
  }

  Future<void> _undo() async {
    final session = _session;
    if (session == null || session.locked) return;
    if (!session.canUndo) {
      notify(context, 'Nothing to undo');
      return;
    }
    final step = await attempt(context, session.undo);
    if (step != null && mounted) {
      showToast(
        context,
        'Undone: ${step.words}',
        actionLabel: 'Put back',
        onAction: _redo,
      );
    }
  }

  Future<void> _redo() async {
    final session = _session;
    if (session == null || session.locked) return;
    if (!session.canRedo) {
      notify(context, 'Nothing to put back');
      return;
    }
    final step = await attempt(context, session.redo);
    if (step != null && mounted) {
      showToast(context, 'Put back: ${step.words}');
    }
  }

  // -------------------------------------------------------------------
  // What is picked.

  /// Whether what is copied from the open file may leave it; says why not.
  bool _mayCopy(DocSession session) {
    if (session.info.mayCopy) return true;
    notify(
      context,
      'The owner of this file does not allow copying from it',
      message: 'With the owner password (under File facts) you can.',
      severity: InfoBarSeverity.warning,
    );
    return false;
  }

  /// Copies the words that are selected or picked; [cut] takes them off the
  /// page too.
  Future<void> _copy({bool cut = false}) async {
    final session = _session;
    final picked = session?.picked;
    if (session == null || picked is PickedField || picked is PickedComment) {
      return;
    }
    if (picked == null || (cut && !_holds(session))) return;
    if (!_mayCopy(session)) return;
    final words = await attempt(context, () => session.wordsOf(picked));
    if (words == null || !mounted) return;
    if (words.isEmpty) {
      notify(
        context,
        'Palimpsest copies words, not pictures',
        message: 'Save the picture as… in its menu writes it to a file.',
      );
      return;
    }
    if (cut && (picked is PickedSeveral && picked.drawings.isNotEmpty)) {
      notify(
        context,
        'There is a picture among them, which cannot be cut',
        message: 'Pick the paragraphs alone, or copy the words and delete.',
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: words));
    if (!mounted) return;
    if (cut) {
      await _removePicked(picked);
    } else {
      showToast(context, 'Copied');
    }
  }

  /// Whether something on a page is picked that the keys may change.
  static bool _holds(DocSession session) =>
      session.tool == Tool.edit &&
      session.info.mayChange &&
      switch (session.picked) {
        PickedBlock() || PickedDrawing() || PickedSeveral() => true,
        _ => false,
      };

  /// The words that were copied, as new text: the next click says where.
  Future<void> _paste() async {
    final session = _session;
    if (session == null ||
        session.locked ||
        session.tool != Tool.edit ||
        !session.info.mayChange) {
      return;
    }
    final copied = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted || session.disposed) return;
    final words = (copied?.text ?? '')
        .replaceAll(RegExp(r'\r\n?'), '\n')
        .trim();
    if (words.isEmpty) {
      notify(context, 'There are no words to paste');
      return;
    }
    session.placing = PlacingText(words);
  }

  /// All the text of the file, or while editing all that stands on the page.
  Future<void> _selectAll() async {
    final session = _session;
    if (session == null || session.locked) return;
    if (session.tool == Tool.edit) {
      if (session.info.mayChange) await attempt(context, session.pickAll);
      return;
    }
    final any = await attempt(context, session.selectAll);
    if (any == false && mounted) {
      notify(context, 'There is no text in this file to select');
    }
  }

  void _remove() {
    final session = _session;
    if (session == null || session.locked) return;
    switch (session.picked) {
      case final Picked picked when _holds(session):
        unawaited(_removePicked(picked));
      case PickedComment(:final comment) when comment.mayChange:
        unawaited(attempt(context, () => session.removeComment(comment)));
      default:
    }
  }

  /// Escape: takes back what is under way, then lets go of what is picked,
  /// then closes the find bar.
  void _escape() {
    final session = _session;
    if (session == null) return _leaveFullScreen();
    if (session.stopDrag case final stop?) {
      stop();
    } else if (session.shaping != null) {
      // A block that is just being sized goes back to what it was.
      unawaited(session.endShaping(keep: false).catchError((_) => null));
    } else if (session.placing != null || session.picked != null) {
      session.pick(null);
    } else if (_view.findOpen) {
      _closeFind();
    } else {
      _leaveFullScreen();
    }
  }

  void _leaveFullScreen() {
    if (widget.desktop?.fullScreen.value ?? false) _fullScreen();
  }

  void _closeFind() {
    unawaited(_session?.search(''));
    _view.findOpen = false;
  }

  /// The next place that was found, or the one before. Where nothing was
  /// looked for yet, the find bar opens.
  void _nextHit([int by = 1]) {
    final session = _session;
    if (session == null) return;
    session.query.isEmpty ? _view.find() : session.nextHit(by);
  }

  /// Looks for the words that are selected (a Mac's ⌘E).
  void _findSelected() {
    final session = _session;
    if (session?.picked case PickedText(:final text)) {
      final words = _oneLine(text);
      if (words.isEmpty || words.endsWith('…')) return;
      _view.findOpen = true;
      unawaited(attempt(context, () => session!.search(words, go: false)));
    }
  }

  Future<void> _goToPage() async {
    final session = _session;
    if (session == null || session.locked) return;
    final last = session.pageCount;
    final typed = await showTextPrompt(
      context,
      title: 'Go to page',
      label: 'You are at page ${session.page + 1} of $last',
      action: 'Go',
    );
    if (typed == null || !mounted || session.disposed) return;
    final page = int.tryParse(typed.trim());
    if (page == null || page < 1 || page > last) {
      notify(
        context,
        'There is no page “${_oneLine(typed)}” in this file',
        message: 'Its pages are 1 to $last.',
        severity: InfoBarSeverity.warning,
      );
      return;
    }
    session.goTo(page - 1);
  }

  Future<void> _removePicked(Picked picked) async {
    final session = _session;
    if (session == null) return;
    final done = await attempt(context, () => session.removePicked(picked));
    if (done == true && mounted) {
      showToast(
        context,
        switch (picked) {
          PickedBlock(whole: true, :final para, :final lines)
              when para != null && lines.length < para.lines.length =>
            'Removed the part of the paragraph on page ${picked.page + 1}',
          PickedBlock(whole: true) =>
            'Removed the paragraph from page ${picked.page + 1}',
          PickedSeveral(:final things) =>
            'Removed ${plural(things, 'thing')} from page ${picked.page + 1}',
          PickedLine() ||
          PickedBlock() => 'Removed the line from page ${picked.page + 1}',
          _ => 'Removed the picture from page ${picked.page + 1}',
        },
        actionLabel: 'Undo',
        onAction: _undo,
      );
    }
  }

  Future<void> _replacePicture(PickedDrawing picked) async {
    final session = _session;
    if (session == null) return;
    final files = await attempt(
      context,
      () => widget.engine.pick(
        'open',
        title: 'The picture to put there',
        filters: [_pictures],
      ),
    );
    if (files == null || files.isEmpty || !mounted) return;
    final done = await attempt(context, () async {
      await session.replaceImage(
        picked.page,
        picked.drawing.drawing,
        files.first,
      );
      return true;
    });
    if (done == true && mounted) {
      showToast(
        context,
        'Replaced the picture on page ${picked.page + 1}',
        actionLabel: 'Undo',
        onAction: _undo,
      );
    }
  }

  /// Where a picture of the file is to be saved: asked with the system's
  /// dialog. A test puts its own answer here.
  @visibleForTesting
  Future<String?> Function(String suggested, String format)? pictureTarget;

  /// Saves a picture of a page as the file holds it: its own pixels, not
  /// the size it is shown at. The PDF is not changed.
  Future<void> _savePicture(PickedDrawing picked) async {
    final session = _session;
    if (session == null) return;
    if (!_mayCopy(session)) return;
    final drawing = picked.drawing.drawing;
    final facts = await attempt(
      context,
      () => session.exportPicture(picked.page, drawing),
    );
    if (facts == null || !mounted) return;
    final format = facts.format;
    final suggested =
        '${p.basenameWithoutExtension(session.path)} page ${picked.page + 1} picture.$format';
    final String? chosen;
    if (pictureTarget != null) {
      chosen = await pictureTarget!(suggested, format);
    } else {
      final files = await attempt(
        context,
        () => widget.engine.pick(
          'save',
          title: 'Save the picture as',
          filters: [
            format == 'jpg'
                ? ('JPEG picture', '*.jpg;*.jpeg')
                : ('PNG picture', '*.png'),
          ],
          folder: p.dirname(session.path),
          name: suggested,
          extension: format,
        ),
      );
      chosen = files == null || files.isEmpty ? null : files.first;
    }
    if (chosen == null || !mounted || session.disposed) return;
    // The file is what its name says: a JPEG is not written as "x.png".
    final ending = p.extension(chosen).toLowerCase();
    final fits = format == 'jpg'
        ? ending == '.jpg' || ending == '.jpeg'
        : ending == '.png';
    final target = fits ? chosen : '$chosen.$format';
    final done = await attempt(
      context,
      () => session.exportPicture(picked.page, drawing, to: target),
    );
    if (done != null && mounted) {
      showToast(
        context,
        'Saved the picture: ${p.basename(target)} (${done.width} × ${done.height} pixels)',
      );
    }
  }

  /// Asks for a picture file; null when none was chosen.
  Future<String?> _choosePicture(String title) async {
    final files = await attempt(
      context,
      () => widget.engine.pick('open', title: title, filters: [_pictures]),
    );
    return files == null || files.isEmpty ? null : files.first;
  }

  /// A picture to add: once chosen, it waits for the click that says where.
  Future<void> _insertPicture() async {
    final session = _session;
    if (session == null) return;
    final file = await _choosePicture('The picture to add');
    if (file == null || !mounted || session.disposed) return;
    session.placing = PlacingPicture(file);
  }

  /// The person's signature, drawn here or chosen as a picture: it waits for
  /// the click that says where, like any picture.
  Future<void> _insertSignature() async {
    final session = _session;
    if (session == null) return;
    final signature = await askSignature(
      context,
      choose: () => _choosePicture('A picture of your signature'),
    );
    if (signature == null || !mounted || session.disposed) return;
    session.placing = PlacingPicture(
      signature.file,
      signature: true,
      temporary: signature.drawn,
    );
  }

  /// Asks where what is selected or picked is to lead, or [at], a link that is
  /// there, and lets it.
  Future<void> _link({(int, PageLink)? at}) async {
    final session = _session;
    if (session == null || session.locked) return;
    final typing = session.typing, picked = session.picked;
    // The keys go to the dialog for a moment: the typing waits.
    typing?.held = true;
    var places = const <LinkPlace>[];
    var words = '';
    if (at == null) {
      places = typing != null
          ? session.typedPlaces
          : picked != null
          ? DocSession.placesOf(picked)
          : const [];
      if (typing != null) words = typing.want.substring(typing.from, typing.to);
      at = (typing != null ? session.typedLink : session.linkOver(places));
      if (at == null && places.isEmpty) return;
    }
    final wish = await askLink(
      context,
      pages: session.pageCount,
      words: words,
      now: at?.$2,
    );
    if (!mounted || session.disposed) return;
    if (wish == null) {
      session.takeKeys();
      return;
    }
    Future<void> lead(LinkAim to) => at == null
        ? session.putLink(places, to)
        : session.changeLink(at.$1, at.$2, to);
    if (wish.point) {
      final from = at == null
          ? places.first
          : (page: at.$1, boxes: at.$2.boxes);
      session.placing = PlacingAim((page, y) async {
        session.placing = null;
        await lead((uri: null, page: page, y: y));
        // Back to the words that are linked now.
        session.goTo(from.page, y: from.boxes.first.top);
        if (mounted) showToast(context, 'It leads to page ${page + 1} now');
      });
      return;
    }
    if (typing != null && !wish.remove && at == null) {
      // What was typed meanwhile may have moved them.
      places = session.typedPlaces;
    }
    await attempt(
      context,
      () => wish.remove ? session.removeLink(at!.$1, at.$2) : lead(wish.aim!),
    );
    session.takeKeys();
  }

  // -------------------------------------------------------------------
  // Comments, bookmarks and the contents.

  Future<void> _markWords(String kind, {bool write = false}) async {
    final session = _session;
    if (session == null || session.locked) return;
    session.author = widget.settings.author;
    await attempt(context, () => session.mark(kind, write: write));
  }

  /// A comment on the words in hand, or a note where the next click is.
  void _comment() {
    final session = _session;
    if (session == null || session.locked) return;
    if (session.hasToMark) {
      unawaited(_markWords('highlight', write: true));
    } else {
      _note();
    }
  }

  void _note() {
    final session = _session;
    if (session == null || session.locked) return;
    session.author = widget.settings.author;
    session.placing = const PlacingNote();
  }

  void _bookmark() {
    final session = _session;
    if (session == null || session.locked) return;
    session.toggleBookmark(session.page);
    showToast(
      context,
      session.pageMark(session.page) == null
          ? 'Took the bookmark off page ${session.page + 1}'
          : 'Bookmarked page ${session.page + 1}',
    );
  }

  static String _oneLine(String words) {
    final line = words.trim().replaceAll(RegExp(r'\s+'), ' ');
    return line.length <= 80 ? line : '${line.substring(0, 80).trimRight()}…';
  }

  Future<void> _bookmarkPlace(int page, double y, {String words = ''}) async {
    final session = _session;
    if (session == null) return;
    await attempt(context, () async {
      var name = _oneLine(words), at = y;
      if (name.isEmpty) {
        final line = await session.lineFrom(page, y);
        (name, at) = (line.words, line.y);
      }
      // Bookmarks are kept outside the file: nothing it says goes there when
      // it is protected.
      if (name.isEmpty || session.info.encrypted) name = 'Page ${page + 1}';
      session.bookmarks = [...session.bookmarks, Bookmark(page, name, at)];
      _view.sidebarOpen = true;
      _view.view = SideView.bookmarks;
    });
  }

  Future<void> _addEntry({(int, double)? at}) async {
    final session = _session;
    if (session == null || session.locked) return;
    final found = await attempt(context, () async {
      if (at == null) {
        if (session.picked case PickedText(
          :final page,
          :final quads,
          :final text,
        )) {
          return (
            page: page,
            y: quads.first.bounds.top - 2,
            name: _oneLine(text),
          );
        }
      }
      final here = session.place.value;
      final (page, y) = at ?? (here.page, here.top ? 0.0 : here.y);
      final line = await session.lineFrom(page, y);
      return (page: page, y: line.y, name: line.words);
    });
    if (found == null || !mounted) return;
    final name = await showTextPrompt(
      context,
      title: 'Add to the contents',
      label: 'Its name, for page ${found.page + 1}',
      initial: found.name,
      action: 'Add',
    );
    if (name == null || name.trim().isEmpty || !mounted || session.disposed) {
      return;
    }
    await attempt(context, () async {
      await session.addEntry(name, found.page, found.y < 0 ? 0 : found.y);
      _view.sidebarOpen = true;
      _view.view = SideView.contents;
    });
  }

  /// A link that leaves the file: says where it goes, and opens it only on
  /// the person's word.
  void _openAddress(String address) {
    final uri = Uri.tryParse(address);
    final known =
        uri != null && const {'http', 'https', 'mailto'}.contains(uri.scheme);
    showMessage(
      context,
      duration: const Duration(seconds: 12),
      builder: (context, close) => InfoBar(
        title: const Text('This link leaves the file'),
        content: Text(address),
        severity: InfoBarSeverity.info,
        onClose: close,
        action: known
            ? Button(
                onPressed: () {
                  close();
                  unawaited(openAddress(address));
                },
                child: const Text('Open it'),
              )
            : Button(
                onPressed: () {
                  close();
                  unawaited(Clipboard.setData(ClipboardData(text: address)));
                },
                child: const Text('Copy the address'),
              ),
      ),
    );
  }

  void _showSuggestion(Suggestion s) {
    final session = _session;
    if (session != null) reviewSuggestion(session, _view, s);
  }

  /// Goes through them, from the one in view or the first there is.
  void _showSuggestions() {
    final session = _session;
    if (session != null) stepReview(session, _view, 0);
  }

  void _showFinding(Finding f) {
    _session?.sawFinding(f);
    _view.finding = f.id;
  }

  void _showFindings() {
    _view.sidebarOpen = true;
    _view.view = SideView.extracted;
  }

  Future<void> _copyFinding(Finding f) async {
    await Clipboard.setData(ClipboardData(text: f.copied));
    _session?.sawFinding(f);
    if (mounted) showToast(context, 'Copied');
  }

  /// Where to write what an assistant took out of the file (tests).
  Future<String?> Function(String suggested, String ending)? findingTarget;

  /// Saves [f] where the person says: a table for a spreadsheet, a text as
  /// Markdown, pictures as the file holds them, each under a number.
  Future<void> _saveFinding(Finding f) async {
    final session = _session;
    if (session == null) return;
    final ending = f.isTable
        ? 'csv'
        : f.isText
        ? 'md'
        : f.pictures.first.format;
    final name = f.title
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final suggested =
        '${name.isEmpty ? 'Extracted' : name.substring(0, math.min(80, name.length)).trim()}.$ending';
    final String? chosen;
    if (findingTarget != null) {
      chosen = await findingTarget!(suggested, ending);
    } else {
      final files = await attempt(
        context,
        () => widget.engine.pick(
          'save',
          title: f.pictures.length > 1
              ? 'Save the pictures as'
              : 'Save “${f.title}” as',
          filters: [
            switch (ending) {
              'csv' => ('Table for a spreadsheet (CSV)', '*.csv'),
              'md' => ('Text (Markdown)', '*.md'),
              'jpg' => ('JPEG picture', '*.jpg;*.jpeg'),
              _ => ('PNG picture', '*.png'),
            },
          ],
          folder: p.dirname(session.path),
          name: suggested,
          extension: ending,
        ),
      );
      chosen = files == null || files.isEmpty ? null : files.first;
    }
    if (chosen == null || !mounted || session.disposed) return;
    final to = p.extension(chosen).toLowerCase() == '.$ending'
        ? chosen
        : '$chosen.$ending';
    final said = await attempt(context, () async {
      if (f.pictures.isEmpty) {
        // The mark at the start tells Excel that it is UTF-8.
        await File(
          to,
        ).writeAsString(f.isTable ? '\u{feff}${f.csv}' : f.text, flush: true);
        return p.basename(to);
      }
      if (f.pictures.length == 1) {
        final one = f.pictures.single;
        await session.exportPicture(one.page, one.drawing.drawing, to: to);
        return p.basename(to);
      }
      // No file that is there already is written over: its number is skipped.
      final base = p.withoutExtension(to);
      var number = 0;
      for (final one in f.pictures) {
        String target;
        do {
          target = '$base ${++number}.${one.format}';
        } while (File(target).existsSync());
        await session.exportPicture(one.page, one.drawing.drawing, to: target);
      }
      return plural(f.pictures.length, 'picture');
    });
    if (said == null) return;
    session.sawFinding(f);
    if (mounted) showToast(context, 'Saved $said');
  }

  Future<void> _ownerPassword() async {
    final session = _session;
    if (session == null) return;
    final password = await showTextPrompt(
      context,
      title: 'Owner password',
      label: 'The owner password of ${session.name}',
      action: 'Use it',
      secret: true,
      help:
          'Whoever protected this file set what may be done with it. Their '
          'owner password lifts that for this window. Palimpsest does not keep it.',
    );
    if (password == null || password.isEmpty || !mounted) return;
    try {
      await session.unlock(password);
    } on EngineError catch (e) {
      if (!mounted) return;
      notify(
        context,
        e.code == 'wrong-password'
            ? 'That is not a password of this file'
            : e.message,
        severity: InfoBarSeverity.warning,
      );
      return;
    }
    if (!mounted) return;
    if (session.info.restricted) {
      notify(
        context,
        'That password opens the file, but it is not the owner password',
        message: 'What the owner did not allow stays as it was.',
        severity: InfoBarSeverity.warning,
      );
    } else {
      showToast(context, 'The file is yours to change now');
    }
  }

  void _facts() {
    final session = _session;
    if (session == null) return;
    unawaited(
      paperDialog<void>(
        context,
        (context) => ListenableBuilder(
          listenable: session,
          builder: (context, _) =>
              _FileFacts(session: session, onOwnerPassword: _ownerPassword),
        ),
      ),
    );
  }

  void _settings([int initial = 0]) => showPalimpsestSettings(
    context,
    settings: widget.settings,
    bridge: widget.bridge,
    initial: initial,
  );

  void _setUpAssistant() =>
      unawaited(setUpAssistant(context, widget.settings, widget.bridge));

  void _shortcuts() => showDialog<void>(
    context: context,
    barrierColor: dialogScrim,
    barrierDismissible: true,
    builder: (context) => const ShortcutsSheet(),
  );

  late final _actions = DocActions(
    save: _save,
    saveCopy: _saveCopy,
    saveProtected: _saveProtected,
    close: _close,
    undo: _undo,
    redo: _redo,
    insertPicture: _insertPicture,
    insertSignature: _insertSignature,
    facts: _facts,
    ownerPassword: _ownerPassword,
    copy: _copy,
    removePicked: _removePicked,
    replacePicture: _replacePicture,
    savePicture: _savePicture,
    openAddress: _openAddress,
    link: _link,
    showSuggestion: _showSuggestion,
    copyFinding: _copyFinding,
    saveFinding: _saveFinding,
    mark: _markWords,
    note: _note,
    bookmark: _bookmark,
    bookmarkPlace: _bookmarkPlace,
    addEntry: _addEntry,
  );

  // -------------------------------------------------------------------
  // Search over everything (Ctrl K).

  List<PaletteItem> _paletteItems() {
    final session = _session;
    final open = session != null && !session.locked;
    final items = <PaletteItem>[
      PaletteItem(
        group: 'Actions',
        icon: AppIcons.folder_open,
        label: 'Open a PDF',
        detail: keyName('Ctrl O'),
        onRun: _choose,
      ),
      if (open) ...[
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.search,
          label: 'Find words in the file',
          detail: keyName('Ctrl F'),
          onRun: _view.find,
        ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.page,
          label: 'Go to a page',
          detail: keyName(goToPageKeys),
          keywords: 'number jump',
          onRun: _goToPage,
        ),
        if (session.canGoBack)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.back,
            label: 'Go back to where you were',
            detail: keyName(backKeys),
            keywords: 'previous view link return',
            onRun: session.goBack,
          ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.text,
          label: session.tool == Tool.read
              ? 'Select all the text of the file'
              : 'Pick everything on this page',
          detail: keyName('Ctrl A'),
          keywords: 'mark copy',
          onRun: _selectAll,
        ),
        PaletteItem(
          group: 'Actions',
          icon: session.tool == Tool.read ? AppIcons.edit : AppIcons.read,
          label: session.tool == Tool.read
              ? 'Edit the file'
              : 'Go back to reading',
          detail: 'F2',
          keywords:
              'tool mode change text move drag size arrange paragraph picture',
          onRun: () =>
              session.tool = session.tool == Tool.read ? Tool.edit : Tool.read,
        ),
        if (session.info.mayChange) ...[
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.text,
            label: 'Add text',
            keywords: 'insert new text block box',
            onRun: () => session.placing = const PlacingText(),
          ),
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.image,
            label: 'Add a picture',
            keywords: 'insert image photo',
            onRun: _insertPicture,
          ),
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.signature,
            label: 'Add your signature',
            keywords: 'insert sign e-sign esign',
            onRun: _insertSignature,
          ),
        ],
        if (session.info.mayComment) ...[
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.highlight,
            label: 'Highlight words',
            detail: keyName('Ctrl Shift H'),
            keywords: 'comment mark annotate marker',
            onRun: () => _markWords('highlight'),
          ),
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.underline,
            label: 'Underline words',
            detail: keyName('Ctrl Shift U'),
            keywords: 'comment mark annotate',
            onRun: () => _markWords('underline'),
          ),
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.strike,
            label: 'Strike words out',
            detail: keyName('Ctrl Shift X'),
            keywords: 'comment mark annotate cross',
            onRun: () => _markWords('strike'),
          ),
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.note,
            label: 'Add a note',
            detail: keyName('Ctrl Shift M'),
            keywords: 'comment sticky annotate remark',
            onRun: _note,
          ),
        ],
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.bookmark,
          label: session.pageMark(session.page) == null
              ? 'Bookmark this page'
              : 'Take the bookmark off this page',
          detail: keyName('Ctrl D'),
          keywords: 'favourite favorite remember place',
          onRun: _bookmark,
        ),
        if (session.info.mayArrange)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.outline,
            label: 'Add the place in view to the contents',
            keywords: 'outline toc chapter heading entry',
            onRun: _addEntry,
          ),
        if (widget.desktop != null)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.folder_open,
            label: showInFolderWords,
            keywords: 'reveal path location explorer finder files folder',
            onRun: _showInFolder,
          ),
        if (session.changed)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.save,
            label: 'Save',
            detail: keyName('Ctrl S'),
            onRun: _save,
          ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.save_copy,
          label: 'Save a copy',
          detail: keyName('Ctrl Shift S'),
          onRun: _saveCopy,
        ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.key,
          label: 'Save with other protection',
          keywords: 'password encrypt lock unlock remove',
          onRun: _saveProtected,
        ),
        if (session.lastStep case final last?)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.undo,
            label: 'Undo: ${last.words}',
            detail: keyName('Ctrl Z'),
            onRun: _undo,
          ),
        if (session.nextStep case final next?)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.redo,
            label: 'Put back: ${next.words}',
            detail: keyName(redoKeys),
            keywords: 'redo restore',
            onRun: _redo,
          ),
        for (final f in session.findings)
          PaletteItem(
            group: 'Extracted',
            icon: AppIcons.table,
            label: f.title,
            detail: findingFacts(f),
            keywords: 'extracted table text pictures assistant',
            onRun: () => _showFinding(f),
          ),
        if (session.waiting.isNotEmpty)
          PaletteItem(
            group: 'Actions',
            icon: AppIcons.robot,
            label: 'Go through what was suggested',
            detail: '${session.waiting.length} waiting',
            keywords: 'changes suggestions assistant',
            onRun: _showSuggestions,
          ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.info,
          label: 'File facts',
          detail: keyName(factsKeys),
          keywords: 'properties protection password producer pages',
          onRun: _facts,
        ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.fit_width,
          label: 'Fit the page to the width of the window',
          detail: keyName('Ctrl 0'),
          keywords: 'zoom',
          onRun: _view.fit,
        ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.page,
          label: 'Show the whole page',
          detail: keyName('Ctrl 9'),
          keywords: 'zoom fit height',
          onRun: _view.fitAll,
        ),
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.document,
          label: 'Show pages at their actual size',
          detail: keyName('Ctrl 1'),
          keywords: 'zoom 100 percent',
          onRun: _actualSize,
        ),
        if (context.dark)
          PaletteItem(
            group: 'Actions',
            icon: widget.settings.darkPages ? AppIcons.sun : AppIcons.moon,
            label: widget.settings.darkPages
                ? 'Show pages in their own colours'
                : 'Show pages on dark paper',
            detail: keyName('Ctrl Shift L'),
            keywords: 'dark light white night colors theme',
            onRun: _paper,
          ),
      ],
      if (_fills)
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.fit_page,
          label: widget.desktop!.fullScreen.value
              ? 'Leave the full screen'
              : 'Fill the screen',
          detail: 'F11',
          keywords: 'full screen fullscreen maximize presentation',
          onRun: _fullScreen,
        ),
      if (session != null)
        PaletteItem(
          group: 'Actions',
          icon: AppIcons.cancel,
          label: 'Close this file',
          detail: keyName('Ctrl W'),
          onRun: _close,
        ),
      PaletteItem(
        group: 'Actions',
        icon: AppIcons.settings,
        label: 'Settings',
        detail: keyName('Ctrl ,'),
        keywords: 'theme dark light assistants',
        onRun: _settings,
      ),
      PaletteItem(
        group: 'Actions',
        icon: AppIcons.robot,
        label: 'Set up an assistant',
        keywords: 'mcp claude code desktop codex connect',
        onRun: _setUpAssistant,
      ),
      PaletteItem(
        group: 'Actions',
        icon: AppIcons.info,
        label: 'Keyboard shortcuts',
        detail: 'F1',
        keywords: 'keys help hotkeys',
        onRun: _shortcuts,
      ),
      PaletteItem(
        group: 'Actions',
        icon: AppIcons.list,
        label: _view.sidebarOpen ? 'Hide the sidebar' : 'Show the sidebar',
        detail: keyName('Ctrl B'),
        onRun: _toggleSidebar,
      ),
    ];
    for (final file in widget.settings.recent) {
      if (session != null && p.equals(file, session.path)) continue;
      items.add(
        PaletteItem(
          group: 'Files',
          icon: AppIcons.document,
          label: p.basename(file),
          detail: p.dirname(file),
          onRun: () => _open(file),
        ),
      );
    }
    if (open) {
      void outline(List<OutlineItem> entries) {
        for (final o in entries) {
          if (o.page >= 0) {
            items.add(
              PaletteItem(
                group: 'Contents',
                icon: AppIcons.outline,
                label: o.title,
                detail: 'Page ${o.page + 1}',
                onRun: () => session.goTo(o.page, y: o.y),
              ),
            );
          }
          outline(o.children);
        }
      }

      outline(session.outlineNow ?? const []);
      for (final m in session.bookmarks) {
        items.add(
          PaletteItem(
            group: 'Bookmarks',
            icon: AppIcons.bookmark,
            label: m.name,
            detail: 'Page ${m.page + 1}',
            onRun: () => session.goTo(m.page, y: m.y),
          ),
        );
      }
      for (var i = 0; i < session.pageCount; i++) {
        items.add(
          PaletteItem(
            group: 'Pages',
            icon: AppIcons.page,
            label: 'Page ${i + 1}',
            keywords: 'p${i + 1}',
            onRun: () => session.goTo(i),
          ),
        );
      }
    }
    return items;
  }

  /// A page as large as it is on paper, for a screen of 96 pixels to an inch.
  void _actualSize() => _view.zoomTo(96 / 72);

  void _zoomBy(double by) => _view.zoomTo(_view.shownZoom.value * by);

  /// Pages on dark paper or in their own colours, while the theme is dark.
  void _paper() => widget.settings.darkPages = !widget.settings.darkPages;

  void _search() => showCommandPalette(
    context,
    items: _paletteItems(),
    placeholder: _session == null
        ? 'Search files and actions'
        : 'Search pages, contents, files and actions',
    most: _session == null ? 40 : 400,
  );

  // -------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final bridge = widget.bridge;
    final opening = _opening;
    final dark = context.dark && widget.settings.darkPages;
    _images?.dark = dark;
    _thumbs?.dark = dark;

    final Widget page = opening != null
        ? _Opening(name: opening)
        : session == null
        ? StartPage(
            settings: widget.settings,
            onOpen: _open,
            onChoose: _choose,
            problem: _problem,
            onAssistant: _setUpAssistant,
          )
        : KeyedSubtree(
            key: ObjectKey(session),
            child: DocPage(
              session: session,
              images: _images!,
              view: _view,
              actions: _actions,
              onPaper: context.dark ? _paper : null,
              doing: bridge?.doing,
            ),
          );

    final window = ListenableBuilder(
      listenable: Listenable.merge([_view, widget.settings, ?session]),
      builder: (context, _) => PaperWindow(
        state: _view.sidebar,
        sidebar: (context, hide) =>
            FieldKeys(child: _sidebar(context, session)),
        // On glass the pages go on under it, and are read beside it however
        // narrow the window is. On paper it takes the room of the bar: where
        // half a screen is all there is, it lies over the page when asked for.
        narrow: context.glass.floats ? 0 : 880,
        // The open file has a frame of its own, with its bar in it.
        framed: session != null && opening == null,
        notices: [if (bridge != null) AssistantApproval(bridge: bridge)],
        onSearch: _search,
        onSettings: _settings,
        // Asked for each time: a file that was locked is open once its
        // password is typed.
        shortcuts: _shortcutsOf(context),
        page: Focus(
          focusNode: _inside,
          canRequestFocus: false,
          skipTraversal: true,
          child: FieldKeys(child: page),
        ),
      ),
    );
    final desktop = widget.desktop;
    return PointerHold(
      child: Listener(
        onPointerDown: _sideButtons,
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _plainKey,
          child: desktop == null
              ? window
              : DropPlace(
                  over: desktop.dropping,
                  open: session != null && !session.locked,
                  child: window,
                ),
        ),
      ),
    );
  }

  List<MenuEntry> _menuBar() => macMenus(
    MacMenuState(
      session: _session,
      view: _view,
      recent: widget.settings.recent,
      front: _front,
      dark: context.dark,
      darkPages: widget.settings.darkPages,
    ),
    _menuActions,
  );

  late final _menuActions = MacMenuActions(
    doc: _actions,
    open: _choose,
    openRecent: _open,
    forgetRecent: () => widget.settings.recent.forEach(widget.settings.forget),
    reveal: _showInFolder,
    settings: _settings,
    shortcuts: _shortcuts,
    search: _search,
    toggleSidebar: _toggleSidebar,
    paste: _paste,
    cut: () => _copy(cut: true),
    remove: _remove,
    selectAll: _selectAll,
    find: _view.find,
    nextHit: _nextHit,
    findSelected: _findSelected,
    goToPage: _goToPage,
    actualSize: _actualSize,
    zoomBy: _zoomBy,
    paper: _paper,
  );

  /// The keys that do something wherever the focus is, but for a text field,
  /// which has its own ([FieldKeys]). They are Ctrl on Windows and Linux and
  /// Command on a Mac, and each system's own names come first where they
  /// differ. docs/keys-and-pointers.md lists them.
  Map<ShortcutActivator, VoidCallback> _shortcutsOf(BuildContext context) {
    final session = _session;
    final open = session != null && !session.locked;
    final mac = AppKeys.mac;
    void go(Go to) => _view.go?.call(to);
    return {
      AppKeys.command(LogicalKeyboardKey.keyO): _choose,
      AppKeys.command(LogicalKeyboardKey.keyW): _closeOrQuit,
      if (!mac) ...{
        const SingleActivator(LogicalKeyboardKey.f4, control: true):
            _closeOrQuit,
        // A Mac has it in the menu of the app.
        const SingleActivator(LogicalKeyboardKey.keyQ, control: true): () =>
            quit(),
      },
      const SingleActivator(LogicalKeyboardKey.f1): _shortcuts,
      // Ctrl ?, which is a key more on some keyboards.
      AppKeys.command(LogicalKeyboardKey.question): _shortcuts,
      AppKeys.command(LogicalKeyboardKey.question, shift: true): _shortcuts,
      AppKeys.command(LogicalKeyboardKey.slash, shift: true): _shortcuts,
      if (linuxKeys)
        const SingleActivator(LogicalKeyboardKey.f9): _toggleSidebar,
      if (_fills) ...{
        const SingleActivator(LogicalKeyboardKey.f11): _fullScreen,
        if (!open) const SingleActivator(LogicalKeyboardKey.escape): _escape,
      },
      if (mac)
        const SingleActivator(
          LogicalKeyboardKey.keyS,
          control: true,
          meta: true,
        ): _toggleSidebar,
      if (open) ...{
        AppKeys.command(LogicalKeyboardKey.keyF): _view.find,
        const SingleActivator(LogicalKeyboardKey.f3): _nextHit,
        const SingleActivator(LogicalKeyboardKey.f3, shift: true): () =>
            _nextHit(-1),
        AppKeys.command(LogicalKeyboardKey.keyG): _nextHit,
        AppKeys.command(LogicalKeyboardKey.keyG, shift: true): () =>
            _nextHit(-1),
        if (mac) AppKeys.command(LogicalKeyboardKey.keyE): _findSelected,
        AppKeys.command(LogicalKeyboardKey.keyN, shift: true): _goToPage,
        if (mac) AppKeys.command(LogicalKeyboardKey.keyG, alt: true): _goToPage,
        if (linuxKeys) AppKeys.command(LogicalKeyboardKey.keyL): _goToPage,
        if (mac) ...{
          AppKeys.command(LogicalKeyboardKey.bracketLeft): session.goBack,
          AppKeys.command(LogicalKeyboardKey.bracketRight): session.goForth,
          AppKeys.command(LogicalKeyboardKey.arrowUp): () => go(Go.first),
          AppKeys.command(LogicalKeyboardKey.arrowDown): () => go(Go.last),
        } else ...{
          // With Alt the arrow keys size what is picked.
          const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): () {
            if (!_holds(session)) session.goBack();
          },
          const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () {
            if (!_holds(session)) session.goForth();
          },
        },
        AppKeys.command(LogicalKeyboardKey.pageUp): () => go(Go.pageBack),
        AppKeys.command(LogicalKeyboardKey.pageDown): () => go(Go.pageOn),
        AppKeys.command(LogicalKeyboardKey.home): () => go(Go.first),
        AppKeys.command(LogicalKeyboardKey.end): () => go(Go.last),
        AppKeys.command(LogicalKeyboardKey.keyD): _bookmark,
        AppKeys.command(LogicalKeyboardKey.keyH, shift: true): () =>
            _markWords('highlight'),
        AppKeys.command(LogicalKeyboardKey.keyU, shift: true): () =>
            _markWords('underline'),
        AppKeys.command(LogicalKeyboardKey.keyX, shift: true): () =>
            _markWords('strike'),
        AppKeys.command(LogicalKeyboardKey.keyM, shift: true): _comment,
        AppKeys.command(LogicalKeyboardKey.keyS): _save,
        AppKeys.command(LogicalKeyboardKey.keyS, shift: true): _saveCopy,
        AppKeys.command(LogicalKeyboardKey.keyZ): _undo,
        AppKeys.command(LogicalKeyboardKey.keyY): _redo,
        AppKeys.command(LogicalKeyboardKey.keyZ, shift: true): _redo,
        AppKeys.command(LogicalKeyboardKey.keyC): _copy,
        AppKeys.command(LogicalKeyboardKey.keyX): () => _copy(cut: true),
        AppKeys.command(LogicalKeyboardKey.keyV): _paste,
        AppKeys.command(LogicalKeyboardKey.keyV, shift: true): _paste,
        if (!mac) ...{
          const SingleActivator(LogicalKeyboardKey.insert, control: true):
              _copy,
          const SingleActivator(LogicalKeyboardKey.delete, shift: true): () =>
              _copy(cut: true),
          const SingleActivator(LogicalKeyboardKey.insert, shift: true): _paste,
        },
        AppKeys.command(LogicalKeyboardKey.keyA): _selectAll,
        AppKeys.command(LogicalKeyboardKey.keyA, shift: true): () =>
            session.pick(null),
        // Some keyboards have + on a key of its own, some with Shift.
        for (final shift in const [false, true])
          for (final key in const [
            LogicalKeyboardKey.equal,
            LogicalKeyboardKey.add,
          ])
            AppKeys.command(key, shift: shift): () => _zoomBy(1.2),
        AppKeys.command(LogicalKeyboardKey.numpadAdd): () => _zoomBy(1.2),
        AppKeys.command(LogicalKeyboardKey.minus): () => _zoomBy(1 / 1.2),
        AppKeys.command(LogicalKeyboardKey.numpadSubtract): () =>
            _zoomBy(1 / 1.2),
        AppKeys.command(LogicalKeyboardKey.digit0): _view.fit,
        AppKeys.command(LogicalKeyboardKey.numpad0): _view.fit,
        AppKeys.command(LogicalKeyboardKey.digit1): _actualSize,
        AppKeys.command(LogicalKeyboardKey.digit2): _view.fit,
        AppKeys.command(LogicalKeyboardKey.digit9): _view.fitAll,
        if (mac)
          AppKeys.command(LogicalKeyboardKey.keyI): _facts
        else
          const SingleActivator(LogicalKeyboardKey.enter, alt: true): _facts,
        if (context.dark)
          AppKeys.command(LogicalKeyboardKey.keyL, shift: true): _paper,
        // What is typed or picked has the keys before the suggestions do.
        AppKeys.command(LogicalKeyboardKey.enter): () {
          if (_view.review == null ||
              session.picked != null ||
              session.typing != null) {
            return;
          }
          unawaited(decideReview(context, session, _view, accept: true));
        },
        const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () =>
            _altArrow(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () =>
            _altArrow(-1),
        const SingleActivator(LogicalKeyboardKey.f2): () =>
            session.tool = session.tool == Tool.read ? Tool.edit : Tool.read,
        const SingleActivator(LogicalKeyboardKey.escape): _escape,
        const SingleActivator(LogicalKeyboardKey.delete): _remove,
        // A small Mac keyboard has no other key to delete with.
        const SingleActivator(LogicalKeyboardKey.backspace): _remove,
      },
    };
  }

  /// Alt and an arrow up or down goes through what an assistant suggests, and
  /// on a Mac with nothing suggested through the pages. What is picked it
  /// makes higher or lower.
  void _altArrow(int by) {
    final session = _session;
    if (session == null || _holds(session)) return;
    if (session.waiting.isNotEmpty) {
      stepReview(session, _view, by);
    } else if (AppKeys.mac) {
      _view.go?.call(by > 0 ? Go.pageOn : Go.pageBack);
    }
  }

  void _toggleSidebar() => _view.sidebarOpen = !_view.sidebarOpen;

  /// Closes the file; with none open, the window.
  void _closeOrQuit() =>
      _session == null && _opening == null ? quit() : unawaited(_close());

  /// Asks the system to end the app, which asks [_exitRequested] first. A
  /// test, which is not to end, puts its own here.
  @visibleForTesting
  VoidCallback quit = () => unawaited(
    ServicesBinding.instance.exitApplication(AppExitType.cancelable),
  );

  // Round the page: what has the focus outside it is no control of the page.
  final _inside = FocusNode(debugLabel: 'page');

  /// A key alone goes through the pages, when no button or field has it.
  KeyEventResult _plainKey(FocusNode node, KeyEvent event) {
    final session = _session;
    final keys = HardwareKeyboard.instance;
    if (event is KeyUpEvent ||
        session == null ||
        session.locked ||
        keys.isControlPressed ||
        keys.isMetaPressed ||
        keys.isAltPressed ||
        fieldHasKeys) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    final atRest = focus == null || _inside.ancestors.contains(focus);
    final shift = keys.isShiftPressed;
    final arrow = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => Go.up,
      LogicalKeyboardKey.arrowDown => Go.down,
      LogicalKeyboardKey.arrowLeft => Go.left,
      LogicalKeyboardKey.arrowRight => Go.right,
      _ => null,
    };
    // They move what is picked.
    if (arrow != null && atRest && _holds(session)) {
      return KeyEventResult.handled;
    }
    final to = switch (event.logicalKey) {
      LogicalKeyboardKey.pageUp when !shift => Go.screenBack,
      LogicalKeyboardKey.pageDown when !shift => Go.screenOn,
      _ when !atRest => null,
      LogicalKeyboardKey.space => shift ? Go.screenBack : Go.screenOn,
      LogicalKeyboardKey.home when !shift => Go.first,
      LogicalKeyboardKey.end when !shift => Go.last,
      _ => shift ? null : arrow,
    };
    if (to == null) return KeyEventResult.ignored;
    _view.go?.call(to);
    return KeyEventResult.handled;
  }

  Widget _sidebar(BuildContext context, DocSession? session) {
    final bridge = widget.bridge;
    final foot = [
      if (bridge != null)
        AssistantRow(
          bridge: bridge,
          session: session,
          onSuggestion: _showSuggestion,
          onSuggestions: _showSuggestions,
          onFinding: _showFinding,
          onFindings: _showFindings,
        ),
      SideRow(
        'Settings',
        key: const ValueKey('side-settings'),
        icon: AppIcons.settings,
        onPressed: _settings,
      ),
    ];
    final search = SideRow(
      'Search',
      key: const ValueKey('side-search'),
      icon: AppIcons.search,
      trailing: Kbd(keyName('Ctrl K')),
      onPressed: _search,
    );
    final openRow = NewRow(
      'Open a PDF',
      key: const ValueKey('side-open'),
      onPressed: _choose,
      trailing: Kbd(keyName('Ctrl O')),
    );
    if (session == null) {
      final recent = widget.settings.recent;
      return AppSidebar(
        name: 'Palimpsest',
        mark: _mark,
        onCollapse: () => _view.sidebarOpen = false,
        top: [openRow, search],
        body: recent.isEmpty
            ? null
            : SideList(
                itemCount: recent.length + 1,
                itemBuilder: (context, i) => i == 0
                    ? const SideLabel('Recent')
                    : SideItem(
                        p.basename(recent[i - 1]),
                        note: p.dirname(recent[i - 1]),
                        onPressed: () => _open(recent[i - 1]),
                      ),
              ),
        foot: foot,
      );
    }
    return AppSidebar(
      name: 'Palimpsest',
      mark: _mark,
      onCollapse: () => _view.sidebarOpen = false,
      top: [
        SideRow(
          'All files',
          key: const ValueKey('side-close'),
          icon: AppIcons.back,
          tooltip: 'Close this file and go back to the start',
          onPressed: _close,
        ),
        openRow,
        search,
        SideLabel(
          session.name,
          trailing: session.changed
              ? Tooltip(
                  message: 'Changes that are not saved yet',
                  child: Dot(context.accent),
                )
              : null,
        ),
      ],
      body: SidePane(
        actions: _actions,
        session: session,
        thumbs: _thumbs!,
        view: _view,
      ),
      foot: foot,
    );
  }
}

/// A file on its way in.
class _Opening extends StatelessWidget {
  final String name;
  const _Opening({required this.name});

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const ProgressRing(),
        const SizedBox(height: 16),
        Text('Opening $name…', style: context.bodySecondary),
      ],
    ),
  );
}

/// What Palimpsest knows about the open file, and what its owner allows.
class _FileFacts extends StatelessWidget {
  final DocSession session;
  final VoidCallback onOwnerPassword;
  const _FileFacts({required this.session, required this.onOwnerPassword});

  @override
  Widget build(BuildContext context) {
    final info = session.info;
    final rows = <(String, String)>[
      ('File', session.path),
      if (info.title.isNotEmpty) ('Title', info.title),
      if (info.author.isNotEmpty) ('Author', info.author),
      ('Pages', '${info.pages}'),
      if (info.format.isNotEmpty) ('Format', info.format),
      if (info.creator.isNotEmpty) ('Made with', info.creator),
      if (info.producer.isNotEmpty) ('Written by', info.producer),
      if (info.fields > 0)
        (
          'Form',
          '${plural(info.fields, 'field')}${info.xfa ? ' (XFA: shown, not filled in)' : ''}',
        ),
      (
        'Protection',
        info.encrypted
            ? '${info.encryption}${info.restricted ? '' : ', opened with all rights'}'
            : 'None',
      ),
      if (info.restricted)
        (
          'Its owner allows',
          [
            info.mayPrint ? 'printing' : 'no printing',
            info.mayCopy ? 'copying text' : 'no copying of text',
            info.mayChange ? 'changes' : 'no changes',
            if (info.fields > 0)
              info.mayFill ? 'filling in the form' : 'no filling in',
          ].join(', '),
        ),
      if (info.repaired) ('Condition', 'Damaged; repaired when it was opened'),
    ];
    return PaperDialog(
      constraints: const BoxConstraints(maxWidth: 600),
      title: Text(session.name),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 130,
                      child: Text(label, style: context.caption),
                    ),
                    Expanded(child: SelectableText(value, style: context.body)),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (info.restricted)
          Button(
            key: const ValueKey('facts-owner'),
            onPressed: onOwnerPassword,
            child: const Text('Enter the owner password'),
          ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
