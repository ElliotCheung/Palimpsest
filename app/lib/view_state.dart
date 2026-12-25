import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:paper_clay/window.dart' show SidebarState;

import 'ui/keys.dart' show Go;

/// What the sidebar lists of the open file.
enum SideView { pages, contents, bookmarks, comments, changes, extracted }

/// How the window is laid out, apart from any one file: whether the sidebar
/// shows and what it lists, how large the pages are drawn, whether the find
/// bar is open.
class ViewState extends ChangeNotifier {
  ViewState() {
    sidebar.addListener(notifyListeners);
  }

  final sidebar = SidebarState();
  bool get sidebarOpen => sidebar.shown;
  set sidebarOpen(bool value) => sidebar.shown = value;

  SideView _view = SideView.pages;
  SideView get view => _view;
  set view(SideView value) {
    if (value == _view) return;
    _view = value;
    notifyListeners();
  }

  bool _fitWidth = true, _fitPage = false;
  double _zoom = 1;

  /// Whether a page is as wide as the window lets it be, up to [fitMost].
  bool get fitWidth => _fitWidth;

  /// Whether a page is as large as lets all of it be seen.
  bool get fitPage => _fitPage;

  /// Logical pixels to a point, when the pages do not follow the window.
  double get zoom => _zoom;

  static const minZoom = 0.2, maxZoom = 8.0;

  /// The largest a page is drawn to fill the window: past this a wide
  /// window shows the page at a size to read, with room beside it.
  static const fitMost = 1.6;

  void fit() {
    if (_fitWidth) return;
    _fitWidth = true;
    _fitPage = false;
    notifyListeners();
  }

  void fitAll() {
    if (_fitPage) return;
    _fitPage = true;
    _fitWidth = false;
    notifyListeners();
  }

  void zoomTo(double value) {
    final zoom = value.clamp(minZoom, maxZoom);
    if (!_fitWidth && !_fitPage && zoom == _zoom) return;
    _fitWidth = _fitPage = false;
    _zoom = zoom;
    notifyListeners();
  }

  /// The zoom the pages are drawn at now, whichever way it was set. The
  /// viewer says it, the tool bar shows it.
  final shownZoom = ValueNotifier<double>(1);

  /// Takes the pages a step on, or back, as a key asks. The viewer sets it
  /// while it shows.
  void Function(Go go)? go;

  /// Which page is at a place in the window, and where on it, in points; null
  /// beside the pages. The viewer sets it while it shows.
  (int page, double x, double y)? Function(Offset global)? pageAt;

  bool _findOpen = false;
  bool get findOpen => _findOpen;
  set findOpen(bool value) {
    if (value == _findOpen) return;
    _findOpen = value;
    notifyListeners();
  }

  /// Counts up each time the find bar is asked for, so it takes the focus
  /// again when it is already open.
  int findAsked = 0;
  void find() {
    findAsked++;
    _findOpen = true;
    notifyListeners();
  }

  String? _review;

  /// The suggestion that is looked at in the bar under the pages, by its id;
  /// null while none is.
  String? get review => _review;
  set review(String? value) {
    if (value == _review) return;
    _review = value;
    notifyListeners();
  }

  /// The suggestions the person put off: the bar does not come up for them by
  /// itself again. They go on waiting under Changes.
  Set<String> putOff = {};
  void putOffReview(Iterable<String> ids) {
    putOff = {...putOff, ...ids};
    _review = null;
    notifyListeners();
  }

  String? _finding;

  /// What an assistant took out of the file and the person opened beside the
  /// pages, by its id.
  String? get finding => _finding;
  set finding(String? value) {
    if (value == _finding) return;
    _finding = value;
    notifyListeners();
  }

  /// Another file is open: nothing of the last one stays in view.
  void anotherFile() {
    _review = _finding = null;
    putOff = {};
    if (_view == SideView.extracted) _view = SideView.pages;
    notifyListeners();
  }

  @override
  void dispose() {
    sidebar.dispose();
    shownZoom.dispose();
    super.dispose();
  }
}
