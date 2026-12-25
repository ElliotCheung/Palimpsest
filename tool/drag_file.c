// The hand of tool/window_test.sh on Linux: a small window in the corner of
// the screen that a file can be dragged from, as from a file manager. xdotool
// moves the mouse. Ends when the drag does, with 0 where the file was taken.
//
//   drag_file <file>
#include <gtk/gtk.h>

static char* uri;
static gboolean taken = FALSE;

static void give(GtkWidget* w, GdkDragContext* c, GtkSelectionData* data, guint info, guint time,
                 gpointer user) {
  gchar* uris[] = {uri, NULL};
  taken = gtk_selection_data_set_uris(data, uris);
}

static void ended(GtkWidget* w, GdkDragContext* c, gpointer user) { gtk_main_quit(); }

int main(int argc, char** argv) {
  gtk_init(&argc, &argv);
  if (argc != 2) return 2;
  uri = g_filename_to_uri(argv[1], NULL, NULL);
  GtkWidget* window = gtk_window_new(GTK_WINDOW_POPUP);
  GtkWidget* handle = gtk_event_box_new();
  gtk_widget_set_size_request(handle, 64, 64);
  gtk_container_add(GTK_CONTAINER(window), handle);
  gtk_drag_source_set(handle, GDK_BUTTON1_MASK, NULL, 0, GDK_ACTION_COPY);
  gtk_drag_source_add_uri_targets(handle);
  g_signal_connect(handle, "drag-data-get", G_CALLBACK(give), NULL);
  g_signal_connect(handle, "drag-end", G_CALLBACK(ended), NULL);
  gtk_window_move(GTK_WINDOW(window), 0, 0);
  gtk_widget_show_all(window);
  gtk_main();
  return taken ? 0 : 1;
}
