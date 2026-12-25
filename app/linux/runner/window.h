#ifndef RUNNER_WINDOW_H_
#define RUNNER_WINDOW_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// What is round the pages and belongs to the desktop: the title of the window,
// its light, its size, the full screen, files dropped on it, the desktop's
// file dialog and its list of recent files. lib/desktop.dart is the other end
// of the channel. Call it once both are made and before the window shows.
void palimpsest_window_attach(GtkWindow* window, FlView* view);

// Whether windows of this desktop have a head bar in place of a title bar.
gboolean palimpsest_window_has_head_bar(GtkWindow* window);

#endif  // RUNNER_WINDOW_H_
