import 'package:flutter/foundation.dart';

/// What the sidebar lists of the open file.
enum SideView { pages, contents, bookmarks, comments, changes }

/// How the window is laid out, apart from any one file: whether the sidebar
/// shows and what it lists, how large the pages are drawn, whether the find
/// bar is open.
class ViewState extends ChangeNotifier {
  bool _sidebarOpen = true;
  bool get sidebarOpen => _sidebarOpen;
  set sidebarOpen(bool value) {
    if (value == _sidebarOpen) return;
    _sidebarOpen = value;
    notifyListeners();
  }

  SideView _view = SideView.pages;
  SideView get view => _view;
  set view(SideView value) {
    if (value == _view) return;
    _view = value;
    notifyListeners();
  }

  bool _fitWidth = true;
  double _zoom = 1;

  /// Whether a page is as wide as the window lets it be, up to [fitMost].
  bool get fitWidth => _fitWidth;

  /// Logical pixels to a point, when the pages do not follow the window.
  double get zoom => _zoom;

  static const minZoom = 0.2, maxZoom = 8.0;

  /// The largest a page is drawn to fill the window: past this a wide
  /// window shows the page at a size to read, with room beside it.
  static const fitMost = 1.6;

  void fit() {
    if (_fitWidth) return;
    _fitWidth = true;
    notifyListeners();
  }

  void zoomTo(double value) {
    final zoom = value.clamp(minZoom, maxZoom);
    if (!_fitWidth && zoom == _zoom) return;
    _fitWidth = false;
    _zoom = zoom;
    notifyListeners();
  }

  /// The zoom the pages are drawn at now, whichever way it was set. The
  /// viewer says it, the tool bar shows it.
  final shownZoom = ValueNotifier<double>(1);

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

  @override
  void dispose() {
    shownZoom.dispose();
    super.dispose();
  }
}
