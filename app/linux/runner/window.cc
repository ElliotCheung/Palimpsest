#include "window.h"

#include <string.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

namespace {

struct Desk {
  GtkWindow* window;
  FlView* view;
  FlMethodChannel* channel;
  GtkCssProvider* css;
  // The size the window goes back to from being maximized, or from the full
  // screen, and what was last said of it.
  int width, height;
  gboolean maximized, full;
  guint due;
};

// -- What desktop this is -----------------------------------------------------

gboolean desktop_is(const char* name) {
  const char* all = g_getenv("XDG_CURRENT_DESKTOP");
  if (all == nullptr) return FALSE;
  g_auto(GStrv) names = g_strsplit(all, ":", -1);
  for (int i = 0; names[i] != nullptr; i++)
    if (g_ascii_strcasecmp(names[i], name) == 0) return TRUE;
  return FALSE;
}

// -- Saying something to the app ----------------------------------------------

void say(Desk* self, const char* method, FlValue* value) {
  g_autoptr(FlValue) owned = value;
  fl_method_channel_invoke_method(self->channel, method, owned, nullptr, nullptr, nullptr);
}

const char* text_of(FlValue* map, const char* key) {
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return nullptr;
  FlValue* value = fl_value_lookup_string(map, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : nullptr;
}

int number_of(FlValue* map, const char* key) {
  FlValue* value = fl_value_lookup_string(map, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_INT
             ? static_cast<int>(fl_value_get_int(value))
             : 0;
}

gboolean truth_of(FlValue* map, const char* key) {
  FlValue* value = fl_value_lookup_string(map, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
         fl_value_get_bool(value);
}

// -- Its title and its light --------------------------------------------------

void set_title(Desk* self, FlValue* said) {
  const char* title = text_of(said, "title");
  gtk_window_set_title(self->window, title != nullptr ? title : "Palimpsest");
  GtkWidget* head = gtk_window_get_titlebar(self->window);
  if (!GTK_IS_HEADER_BAR(head)) return;
  // A head bar has the file and its folder, as GNOME's own programs do.
  const char* name = text_of(said, "name");
  const char* folder = text_of(said, "folder");
  gtk_header_bar_set_title(GTK_HEADER_BAR(head), name != nullptr ? name : "Palimpsest");
  gtk_header_bar_set_subtitle(GTK_HEADER_BAR(head),
                              name != nullptr && folder != nullptr && *folder != '\0' ? folder
                                                                                      : nullptr);
}

// The title bar goes light and dark with the app, which need not follow the
// desktop, and a head bar has the colour of the paper under it.
void set_dark(Desk* self, gboolean dark) {
  g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", dark, nullptr);
  const char* paper = dark ? "#1c1b19" : "#f4f2ec";
  const char* ink = dark ? "#ece9e1" : "#1f1e1b";
  g_autofree gchar* css = g_strdup_printf(
      "headerbar.palimpsest { background: %s; color: %s; box-shadow: none; border-color: %s; }",
      paper, ink, paper);
  gtk_css_provider_load_from_data(self->css, css, -1, nullptr);
}

// -- Its size -----------------------------------------------------------------

void say_place(Desk* self) {
  self->due = 0;
  FlValue* place = fl_value_new_map();
  fl_value_set_string_take(place, "width", fl_value_new_int(self->width));
  fl_value_set_string_take(place, "height", fl_value_new_int(self->height));
  fl_value_set_string_take(place, "maximized", fl_value_new_bool(self->maximized));
  say(self, "placed", place);
}

// A window that is dragged by its corner says so dozens of times a second.
void place_later(Desk* self) {
  if (self->due != 0) g_source_remove(self->due);
  self->due = g_timeout_add(
      300,
      [](gpointer data) -> gboolean {
        say_place(static_cast<Desk*>(data));
        return G_SOURCE_REMOVE;
      },
      self);
}

gboolean configured(GtkWidget*, GdkEvent*, gpointer data) {
  auto* self = static_cast<Desk*>(data);
  GdkWindow* inner = gtk_widget_get_window(GTK_WIDGET(self->window));
  const auto state = inner == nullptr ? 0 : gdk_window_get_state(inner);
  if (state & (GDK_WINDOW_STATE_MAXIMIZED | GDK_WINDOW_STATE_FULLSCREEN | GDK_WINDOW_STATE_TILED))
    return FALSE;
  int width = 0, height = 0;
  gtk_window_get_size(self->window, &width, &height);
  if (width == self->width && height == self->height) return FALSE;
  self->width = width;
  self->height = height;
  place_later(self);
  return FALSE;
}

gboolean changed_state(GtkWidget*, GdkEventWindowState* event, gpointer data) {
  auto* self = static_cast<Desk*>(data);
  const gboolean full = (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
  if (full != self->full) {
    self->full = full;
    say(self, "fullScreen", fl_value_new_bool(full));
  }
  const gboolean maximized = (event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0;
  if (!full && maximized != self->maximized) {
    self->maximized = maximized;
    place_later(self);
  }
  return FALSE;
}

void set_place(Desk* self, FlValue* said) {
  int width = number_of(said, "width"), height = number_of(said, "height");
  if (width <= 0 || height <= 0) return;
  // No larger than the screen it opens on, which may be another than last time.
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(self->window));
  GdkMonitor* monitor = gdk_display_get_primary_monitor(display);
  if (monitor == nullptr) monitor = gdk_display_get_monitor(display, 0);
  if (monitor != nullptr) {
    GdkRectangle room;
    gdk_monitor_get_workarea(monitor, &room);
    width = MIN(width, room.width);
    height = MIN(height, room.height);
  }
  self->width = width;
  self->height = height;
  gtk_window_set_default_size(self->window, width, height);
  self->maximized = truth_of(said, "maximized");
  if (self->maximized) gtk_window_maximize(self->window);
}

// -- Files --------------------------------------------------------------------

FlValue* paths_of(gchar** uris) {
  FlValue* files = fl_value_new_list();
  for (int i = 0; uris != nullptr && uris[i] != nullptr; i++) {
    g_autofree gchar* path = g_filename_from_uri(uris[i], nullptr, nullptr);
    if (path != nullptr) fl_value_append_take(files, fl_value_new_string(path));
  }
  return files;
}

gboolean drag_over(GtkWidget*, GdkDragContext*, gint, gint, guint, gpointer data) {
  auto* self = static_cast<Desk*>(data);
  if (g_object_get_data(G_OBJECT(self->view), "over") == nullptr) {
    g_object_set_data(G_OBJECT(self->view), "over", self);
    say(self, "dropping", fl_value_new_bool(TRUE));
  }
  return FALSE;
}

void drag_left(GtkWidget*, GdkDragContext*, guint, gpointer data) {
  auto* self = static_cast<Desk*>(data);
  g_object_set_data(G_OBJECT(self->view), "over", nullptr);
  say(self, "dropping", fl_value_new_bool(FALSE));
}

void dropped(GtkWidget*, GdkDragContext*, gint x, gint y, GtkSelectionData* what, guint, guint,
             gpointer data) {
  auto* self = static_cast<Desk*>(data);
  g_auto(GStrv) uris = gtk_selection_data_get_uris(what);
  FlValue* drop = fl_value_new_map();
  fl_value_set_string_take(drop, "files", paths_of(uris));
  fl_value_set_string_take(drop, "x", fl_value_new_float(x));
  fl_value_set_string_take(drop, "y", fl_value_new_float(y));
  say(self, "drop", drop);
}

// The list of recent files that every program of the desktop shares.
void set_recent(FlValue* said) {
  GtkRecentManager* recent = gtk_recent_manager_get_default();
  const char* opened = text_of(said, "opened");
  if (opened != nullptr) {
    g_autofree gchar* uri = g_filename_to_uri(opened, nullptr, nullptr);
    GtkRecentData facts = {};
    facts.mime_type = const_cast<gchar*>("application/pdf");
    facts.app_name = const_cast<gchar*>("Palimpsest");
    facts.app_exec = const_cast<gchar*>("palimpsest %f");
    if (uri != nullptr) gtk_recent_manager_add_full(recent, uri, &facts);
  }
  FlValue* gone = fl_value_lookup_string(said, "gone");
  if (gone == nullptr || fl_value_get_type(gone) != FL_VALUE_TYPE_LIST) return;
  for (size_t i = 0; i < fl_value_get_length(gone); i++) {
    g_autofree gchar* uri =
        g_filename_to_uri(fl_value_get_string(fl_value_get_list_value(gone, i)), nullptr, nullptr);
    if (uri != nullptr) gtk_recent_manager_remove_item(recent, uri, nullptr);
  }
}

// Shows a file among the others in its folder. GNOME's, KDE's and most other
// file managers answer to this name; where none does, the folder is opened.
void reveal(Desk* self, const char* path) {
  g_autofree gchar* uri = g_filename_to_uri(path, nullptr, nullptr);
  g_autofree gchar* folder = g_path_get_dirname(path);
  gchar* folder_uri = g_filename_to_uri(folder, nullptr, nullptr);
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (uri == nullptr || bus == nullptr) {
    if (folder_uri != nullptr)
      gtk_show_uri_on_window(self->window, folder_uri, GDK_CURRENT_TIME, nullptr);
    g_free(folder_uri);
    return;
  }
  const gchar* uris[] = {uri, nullptr};
  g_dbus_connection_call(
      bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
      "org.freedesktop.FileManager1", "ShowItems", g_variant_new("(^ass)", uris, ""), nullptr,
      G_DBUS_CALL_FLAGS_NONE, 5000, nullptr,
      [](GObject* source, GAsyncResult* result, gpointer data) {
        g_autofree gchar* folder_uri = static_cast<gchar*>(data);
        g_autoptr(GVariant) answer =
            g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, nullptr);
        if (answer == nullptr && folder_uri != nullptr)
          gtk_show_uri_on_window(nullptr, folder_uri, GDK_CURRENT_TIME, nullptr);
      },
      folder_uri);
}

void picked(GtkNativeDialog* dialog, gint answer, gpointer data) {
  g_autoptr(FlMethodCall) call = static_cast<FlMethodCall*>(data);
  g_autoptr(FlValue) files = fl_value_new_list();
  if (answer == GTK_RESPONSE_ACCEPT) {
    FlValue* asked = fl_method_call_get_args(call);
    const char* kind = text_of(asked, "kind");
    const char* extension = text_of(asked, "extension");
    GSList* names = gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(dialog));
    for (GSList* one = names; one != nullptr; one = one->next) {
      g_autofree gchar* base = g_path_get_basename(static_cast<gchar*>(one->data));
      const bool bare = extension != nullptr && g_strcmp0(kind, "save") == 0 &&
                        strrchr(base, '.') == nullptr;
      g_autofree gchar* path = bare ? g_strconcat(static_cast<gchar*>(one->data), ".", extension,
                                                  nullptr)
                                    : g_strdup(static_cast<gchar*>(one->data));
      fl_value_append_take(files, fl_value_new_string(path));
    }
    g_slist_free_full(names, g_free);
  }
  fl_method_call_respond_success(call, files, nullptr);
  gtk_native_dialog_destroy(dialog);
  g_object_unref(dialog);
}

// The desktop's file dialog, over this window. False on KDE, whose own dialog
// GTK cannot show: the engine asks kdialog for it (native/src/shell_linux.cpp).
gboolean pick(Desk* self, FlMethodCall* call) {
  if (desktop_is("KDE")) {
    g_autofree gchar* kdialog = g_find_program_in_path("kdialog");
    if (kdialog != nullptr) return FALSE;
  }
  FlValue* asked = fl_method_call_get_args(call);
  const char* kind = text_of(asked, "kind");
  const char* title = text_of(asked, "title");
  const char* folder = text_of(asked, "folder");
  const char* name = text_of(asked, "name");
  const bool save = g_strcmp0(kind, "save") == 0;
  const bool folders = g_strcmp0(kind, "folder") == 0;
  GtkFileChooserNative* dialog = gtk_file_chooser_native_new(
      title, self->window,
      save      ? GTK_FILE_CHOOSER_ACTION_SAVE
      : folders ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER
                : GTK_FILE_CHOOSER_ACTION_OPEN,
      nullptr, nullptr);
  GtkFileChooser* chooser = GTK_FILE_CHOOSER(dialog);
  gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(dialog), TRUE);
  gtk_file_chooser_set_select_multiple(chooser, g_strcmp0(kind, "openMany") == 0);
  if (folder != nullptr) gtk_file_chooser_set_current_folder(chooser, folder);
  if (save) {
    gtk_file_chooser_set_do_overwrite_confirmation(chooser, TRUE);
    if (name != nullptr) gtk_file_chooser_set_current_name(chooser, name);
  }
  FlValue* filters = fl_value_lookup_string(asked, "filters");
  if (!folders && filters != nullptr && fl_value_get_type(filters) == FL_VALUE_TYPE_LIST) {
    for (size_t i = 0; i < fl_value_get_length(filters); i++) {
      FlValue* one = fl_value_get_list_value(filters, i);
      GtkFileFilter* filter = gtk_file_filter_new();
      gtk_file_filter_set_name(filter, fl_value_get_string(fl_value_get_list_value(one, 0)));
      g_auto(GStrv) patterns =
          g_strsplit(fl_value_get_string(fl_value_get_list_value(one, 1)), ";", -1);
      for (int n = 0; patterns[n] != nullptr; n++) {
        gtk_file_filter_add_pattern(filter, patterns[n]);
        // Unlike the other systems, this one minds a "REPORT.PDF".
        g_autofree gchar* loud = g_ascii_strup(patterns[n], -1);
        gtk_file_filter_add_pattern(filter, loud);
      }
      gtk_file_chooser_add_filter(chooser, filter);
    }
  }
  g_signal_connect(dialog, "response", G_CALLBACK(picked), g_object_ref(call));
  gtk_native_dialog_show(GTK_NATIVE_DIALOG(dialog));
  return TRUE;
}

// -- The channel --------------------------------------------------------------

void asked(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* self = static_cast<Desk*>(data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* said = fl_method_call_get_args(call);
  if (strcmp(method, "setDark") == 0) {
    set_dark(self, fl_value_get_type(said) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(said));
  } else if (strcmp(method, "title") == 0) {
    set_title(self, said);
  } else if (strcmp(method, "place") == 0) {
    set_place(self, said);
  } else if (strcmp(method, "fullScreen") == 0) {
    fl_value_get_bool(said) ? gtk_window_fullscreen(self->window)
                            : gtk_window_unfullscreen(self->window);
  } else if (strcmp(method, "recent") == 0) {
    set_recent(said);
  } else if (strcmp(method, "reveal") == 0) {
    reveal(self, fl_value_get_string(said));
  } else if (strcmp(method, "pick") == 0 && pick(self, call)) {
    return;  // It answers when the dialog closes.
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

void gone(gpointer data) {
  auto* self = static_cast<Desk*>(data);
  if (self->due != 0) g_source_remove(self->due);
  g_clear_object(&self->channel);
  g_clear_object(&self->css);
  g_free(self);
}

}  // namespace

gboolean palimpsest_window_has_head_bar(GtkWindow* window) {
  // GTK's own switch, for whoever wants it either way.
  const char* wanted = g_getenv("GTK_CSD");
  if (wanted != nullptr) return strcmp(wanted, "0") != 0;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen))
    return g_strcmp0(gdk_x11_screen_get_window_manager_name(screen), "GNOME Shell") == 0;
#endif
  // On Wayland KDE and others give a window the title bar of the desktop; one
  // with a head bar of its own would stand out there.
  return desktop_is("GNOME") || desktop_is("Unity") || desktop_is("Pantheon") ||
         g_getenv("XDG_CURRENT_DESKTOP") == nullptr;
}

void palimpsest_window_attach(GtkWindow* window, FlView* view) {
  auto* self = g_new0(Desk, 1);
  self->window = window;
  self->view = view;
  gtk_window_get_default_size(window, &self->width, &self->height);
  // The least the bar over the pages has room in: half of a small screen.
  gtk_widget_set_size_request(GTK_WIDGET(view), 560, 400);
  g_object_set_data_full(G_OBJECT(window), "palimpsest", self, gone);

  self->css = gtk_css_provider_new();
  gtk_style_context_add_provider_for_screen(gtk_window_get_screen(window),
                                            GTK_STYLE_PROVIDER(self->css),
                                            GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  if (GtkWidget* head = gtk_window_get_titlebar(window))
    gtk_style_context_add_class(gtk_widget_get_style_context(head), "palimpsest");

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel =
      fl_method_channel_new(fl_engine_get_binary_messenger(fl_view_get_engine(view)),
                            "palimpsest/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, asked, self, nullptr);

  g_signal_connect(window, "configure-event", G_CALLBACK(configured), self);
  g_signal_connect(window, "window-state-event", G_CALLBACK(changed_state), self);

  gtk_drag_dest_set(GTK_WIDGET(view),
                    static_cast<GtkDestDefaults>(GTK_DEST_DEFAULT_MOTION | GTK_DEST_DEFAULT_DROP),
                    nullptr, 0, GDK_ACTION_COPY);
  gtk_drag_dest_add_uri_targets(GTK_WIDGET(view));
  g_signal_connect(view, "drag-motion", G_CALLBACK(drag_over), self);
  g_signal_connect(view, "drag-leave", G_CALLBACK(drag_left), self);
  g_signal_connect(view, "drag-data-received", G_CALLBACK(dropped), self);
}
