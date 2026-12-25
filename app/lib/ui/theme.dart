/// The look, the pieces and the window come from the paper_clay package,
/// shared with Imprint, Folio, Platen, Ember and Spindle; change them there.
/// A file of the interface imports this one, which adds Palimpsest's own icon
/// names.
library;

export 'package:paper_clay/window.dart';

export 'icons.dart';

/// The method channel Palimpsest's Windows runner listens on
/// (windows/runner/flutter_window.cpp) to tint the title bar.
const windowChannel = 'palimpsest/window';
