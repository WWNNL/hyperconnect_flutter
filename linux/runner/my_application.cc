#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <gdk-pixbuf/gdk-pixbuf.h>
#include <gio/gio.h>

#include <cstdint>
#include <cstring>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* clipboard_channel;
  FlMethodChannel* drop_channel;
  gboolean drop_hover;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)


static gboolean clipboard_text_is_image_placeholder(const gchar* text) {
  if (text == nullptr) return FALSE;
  // KDE Klipper represents image clipboard entries as "▨ WIDTHxHEIGHT".
  return strncmp(text, "\xE2\x96\xA8 ", 4) == 0;
}

static gchar* clipboard_klipper_get() {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) conn =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (conn == nullptr) return nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      conn, "org.kde.klipper", "/klipper", "org.kde.klipper.klipper",
      "getClipboardContents", nullptr, G_VARIANT_TYPE("(s)"),
      G_DBUS_CALL_FLAGS_NONE, 500, nullptr, &error);
  if (reply == nullptr) return nullptr;
  const gchar* text = nullptr;
  g_variant_get(reply, "(&s)", &text);
  if (text == nullptr || *text == '\0') return nullptr;
  if (clipboard_text_is_image_placeholder(text)) return nullptr;
  return g_strdup(text);
}

static gboolean clipboard_klipper_set(const gchar* text) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) conn =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (conn == nullptr) return FALSE;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      conn, "org.kde.klipper", "/klipper", "org.kde.klipper.klipper",
      "setClipboardContents", g_variant_new("(s)", text), G_VARIANT_TYPE("()"),
      G_DBUS_CALL_FLAGS_NONE, 500, nullptr, &error);
  return reply != nullptr;
}

// Native drag-and-drop handling. The portal FileTransfer key must be resolved
// synchronously inside the GTK drop callback: if we wait for a Dart round-trip,
// the source application may stop the transfer first and RetrieveFiles fails
// with "Invalid transfer".
static void drop_paths_add_line(GPtrArray* out, const gchar* raw) {
  if (raw == nullptr) return;
  g_autofree gchar* line = g_strdup(raw);
  g_strstrip(line);
  if (*line == '\0' || line[0] == '#') return;
  if (g_strcmp0(line, "copy") == 0 || g_strcmp0(line, "cut") == 0) return;
  gsize len = strlen(line);
  if (len >= 2 && line[0] == '"' && line[len - 1] == '"') {
    gchar* inner = g_strndup(line + 1, len - 2);
    g_strstrip(inner);
    g_free(line);
    line = inner;
    len = strlen(line);
  }
  if (g_str_has_prefix(line, "file://")) {
    gchar* filename = g_filename_from_uri(line, nullptr, nullptr);
    if (filename != nullptr) g_ptr_array_add(out, filename);
    return;
  }
  if (line[0] == '/' ||
      (len >= 3 && g_ascii_isalpha(line[0]) && line[1] == ':' &&
       (line[2] == '/' || line[2] == '\\'))) {
    g_ptr_array_add(out, g_strdup(line));
  }
}

static void drop_portal_retrieve(const gchar* raw, GPtrArray* out) {
  if (raw == nullptr) return;
  g_autofree gchar* key = g_strdup(raw);
  g_strstrip(key);
  if (*key == '\0') return;
  GError* error = nullptr;
  GDBusConnection* conn = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (conn == nullptr) {
    g_printerr("[hyperconnect] portal drop bus failed: %s\n",
               error != nullptr ? error->message : "unknown");
    if (error != nullptr) g_error_free(error);
    return;
  }
  GVariantBuilder opts;
  g_variant_builder_init(&opts, G_VARIANT_TYPE("a{sv}"));
  GVariant* reply = g_dbus_connection_call_sync(
      conn, "org.freedesktop.portal.Documents",
      "/org/freedesktop/portal/documents", "org.freedesktop.portal.FileTransfer",
      "RetrieveFiles", g_variant_new("(sa{sv})", key, &opts),
      G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NONE, 2000, nullptr, &error);
  if (reply != nullptr) {
    GVariantIter* iter = nullptr;
    g_variant_get(reply, "(as)", &iter);
    const gchar* path = nullptr;
    while (g_variant_iter_loop(iter, "&s", &path)) {
      if (path != nullptr && *path != '\0') {
        g_ptr_array_add(out, g_strdup(path));
      }
    }
    g_variant_iter_free(iter);
    g_variant_unref(reply);
  } else {
    g_printerr("[hyperconnect] portal drop retrieve failed: %s\n",
               error != nullptr ? error->message : "unknown");
    if (error != nullptr) g_error_free(error);
  }
  g_object_unref(conn);
}

static void drop_send_hover(MyApplication* self, gboolean hover) {
  self->drop_hover = hover;
  if (self->drop_channel == nullptr) return;
  FlValue* args = fl_value_new_bool(hover);
  fl_method_channel_invoke_method(self->drop_channel, "hover", args, nullptr,
                                  nullptr, nullptr);
  fl_value_unref(args);
}

static void drop_motion_cb(GtkWidget* widget, GdkDragContext* context, gint x,
                           gint y, guint time, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self->drop_hover) drop_send_hover(self, TRUE);
}

static void drop_leave_cb(GtkWidget* widget, GdkDragContext* context,
                          guint time, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->drop_hover) drop_send_hover(self, FALSE);
}

static void drop_data_received_cb(GtkWidget* widget, GdkDragContext* context,
                                  gint x, gint y, GtkSelectionData* data,
                                  guint info, guint time, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  GPtrArray* paths = g_ptr_array_new_with_free_func(g_free);
  g_autofree gchar* target = gdk_atom_name(gtk_selection_data_get_target(data));
  gint length = gtk_selection_data_get_length(data);
  const guchar* raw = gtk_selection_data_get_data(data);
  if (length > 0 && raw != nullptr) {
    g_autofree gchar* payload =
        g_strndup(reinterpret_cast<const gchar*>(raw),
                  static_cast<gsize>(length));
    if (target != nullptr &&
        g_strcmp0(target, "application/vnd.portal.filetransfer") == 0) {
      drop_portal_retrieve(payload, paths);
    } else {
      gchar** uris = gtk_selection_data_get_uris(data);
      if (uris != nullptr && uris[0] != nullptr) {
        for (gint i = 0; uris[i] != nullptr; i++) {
          gchar* filename = g_filename_from_uri(uris[i], nullptr, nullptr);
          if (filename != nullptr) {
            g_ptr_array_add(paths, filename);
          } else {
            drop_paths_add_line(paths, uris[i]);
          }
        }
        g_strfreev(uris);
      } else {
        gchar** lines = g_strsplit(payload, "\n", -1);
        for (gint i = 0; lines[i] != nullptr; i++) {
          drop_paths_add_line(paths, lines[i]);
        }
        g_strfreev(lines);
      }
    }
  }
  if (self->drop_channel != nullptr) {
    FlValue* args = fl_value_new_list();
    for (guint i = 0; i < paths->len; i++) {
      fl_value_append_take(
          args, fl_value_new_string(
                    static_cast<const gchar*>(g_ptr_array_index(paths, i))));
    }
    fl_method_channel_invoke_method(self->drop_channel, "drop", args, nullptr,
                                    nullptr, nullptr);
    fl_value_unref(args);
  }
  drop_send_hover(self, FALSE);
  g_ptr_array_free(paths, TRUE);
  gtk_drag_finish(context, TRUE, FALSE, time);
}

static FlValue* clipboard_read_value() {
  GtkClipboard* cb = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  if (gtk_clipboard_wait_is_uris_available(cb)) {
    gchar** uris = gtk_clipboard_wait_for_uris(cb);
    if (uris != nullptr && uris[0] != nullptr) {
      FlValue* uris_list = fl_value_new_list();
      for (int i = 0; uris[i] != nullptr; i++) {
        fl_value_append_take(uris_list, fl_value_new_string(uris[i]));
      }
      g_strfreev(uris);
      FlValue* map = fl_value_new_map();
      fl_value_set_string_take(map, "type", fl_value_new_string("files"));
      fl_value_set_string_take(map, "uris", uris_list);
      return map;
    }
    if (uris != nullptr) g_strfreev(uris);
  }
  // KDE Wayland: read from Klipper via D-Bus, because background GTK/XWayland
  // clipboard reads can be stale when the app does not own focus.
  gchar* klipper_text = clipboard_klipper_get();
  if (klipper_text != nullptr) {
    FlValue* map = fl_value_new_map();
    fl_value_set_string_take(map, "type", fl_value_new_string("text"));
    fl_value_set_string_take(map, "text", fl_value_new_string(klipper_text));
    g_free(klipper_text);
    return map;
  }
  gchar* text = gtk_clipboard_wait_for_text(cb);
  if (text != nullptr && *text != '\0' && !clipboard_text_is_image_placeholder(text)) {
    FlValue* map = fl_value_new_map();
    fl_value_set_string_take(map, "type", fl_value_new_string("text"));
    fl_value_set_string_take(map, "text", fl_value_new_string(text));
    g_free(text);
    return map;
  }
  if (text != nullptr) g_free(text);
  GdkPixbuf* pix = nullptr;
  if (gtk_clipboard_wait_is_image_available(cb)) {
    pix = gtk_clipboard_wait_for_image(cb);
  }
  if (pix != nullptr) {
    int width = gdk_pixbuf_get_width(pix);
    int height = gdk_pixbuf_get_height(pix);
    int channels = gdk_pixbuf_get_n_channels(pix);
    int rowstride = gdk_pixbuf_get_rowstride(pix);
    const guchar* pixels = gdk_pixbuf_read_pixels(pix);
    if (width > 0 && height > 0 && pixels != nullptr) {
      std::vector<uint8_t> rgba(static_cast<size_t>(width) * height * 4);
      for (int y = 0; y < height; y++) {
        const guchar* src = pixels + static_cast<size_t>(y) * rowstride;
        uint8_t* dst = rgba.data() + static_cast<size_t>(y) * width * 4;
        for (int x = 0; x < width; x++) {
          if (channels >= 4) {
            dst[x * 4] = src[x * channels];
            dst[x * 4 + 1] = src[x * channels + 1];
            dst[x * 4 + 2] = src[x * channels + 2];
            dst[x * 4 + 3] = src[x * channels + 3];
          } else if (channels == 3) {
            dst[x * 4] = src[x * 3];
            dst[x * 4 + 1] = src[x * 3 + 1];
            dst[x * 4 + 2] = src[x * 3 + 2];
            dst[x * 4 + 3] = 255;
          } else {
            uint8_t g = src[x * channels];
            dst[x * 4] = g;
            dst[x * 4 + 1] = g;
            dst[x * 4 + 2] = g;
            dst[x * 4 + 3] = 255;
          }
        }
      }
      FlValue* map = fl_value_new_map();
      fl_value_set_string_take(map, "type", fl_value_new_string("image"));
      fl_value_set_string_take(map, "width", fl_value_new_int(width));
      fl_value_set_string_take(map, "height", fl_value_new_int(height));
      fl_value_set_string_take(
          map, "rgba", fl_value_new_uint8_list(rgba.data(), rgba.size()));
      g_object_unref(pix);
      return map;
    }
    g_object_unref(pix);
  }
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "type", fl_value_new_string("none"));
  return map;
}

struct ClipboardFileData {
  gchar* uri_list;
  gchar* gnome_list;
};

static void clipboard_file_get_cb(GtkClipboard* clipboard,
                                  GtkSelectionData* selection,
                                  guint info,
                                  gpointer user_data) {
  ClipboardFileData* data = static_cast<ClipboardFileData*>(user_data);
  if (data == nullptr) return;
  const gchar* payload = info == 0 ? data->uri_list : data->gnome_list;
  const gchar* target =
      info == 0 ? "text/uri-list" : "x-special/gnome-copied-files";
  if (payload == nullptr) return;
  gtk_selection_data_set(selection, gdk_atom_intern(target, FALSE), 8,
                         reinterpret_cast<const guchar*>(payload),
                         static_cast<gint>(strlen(payload)));
}

static void clipboard_file_clear_cb(GtkClipboard* clipboard,
                                    gpointer user_data) {
  ClipboardFileData* data = static_cast<ClipboardFileData*>(user_data);
  if (data == nullptr) return;
  g_free(data->uri_list);
  g_free(data->gnome_list);
  g_free(data);
}

static void clipboard_method_call_cb(FlMethodChannel* channel,
                                     FlMethodCall* method_call,
                                     gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "read") == 0) {
    FlValue* result = clipboard_read_value();
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    fl_value_unref(result);
    fl_method_call_respond(method_call, response, nullptr);
  } else if (g_strcmp0(method, "writeImage") == 0) {
    bool written = false;
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* w_val = fl_value_lookup_string(args, "width");
      FlValue* h_val = fl_value_lookup_string(args, "height");
      FlValue* rgba_val = fl_value_lookup_string(args, "rgba");
      if (w_val != nullptr && h_val != nullptr && rgba_val != nullptr &&
          fl_value_get_type(w_val) == FL_VALUE_TYPE_INT &&
          fl_value_get_type(h_val) == FL_VALUE_TYPE_INT &&
          fl_value_get_type(rgba_val) == FL_VALUE_TYPE_UINT8_LIST) {
        int width = static_cast<int>(fl_value_get_int(w_val));
        int height = static_cast<int>(fl_value_get_int(h_val));
        const uint8_t* rgba = fl_value_get_uint8_list(rgba_val);
        size_t rgba_len = fl_value_get_length(rgba_val);
        if (width > 0 && height > 0 && rgba_len == static_cast<size_t>(width) * height * 4) {
          GdkPixbuf* pix = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, width, height);
          if (pix != nullptr) {
            guchar* dst_pixels = gdk_pixbuf_get_pixels(pix);
            int rowstride = gdk_pixbuf_get_rowstride(pix);
            for (int y = 0; y < height; y++) {
              memcpy(dst_pixels + y * rowstride, rgba + static_cast<size_t>(y) * width * 4,
                     static_cast<size_t>(width) * 4);
            }
            GtkClipboard* cb = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
            gtk_clipboard_set_image(cb, pix);
            g_object_unref(pix);
            written = true;
          }
        }
      }
    }
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_success_response_new(fl_value_new_bool(written)));
    fl_method_call_respond(method_call, response, nullptr);
  } else if (g_strcmp0(method, "writeText") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    const gchar* text = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* text_val = fl_value_lookup_string(args, "text");
      if (text_val != nullptr && fl_value_get_type(text_val) == FL_VALUE_TYPE_STRING) {
        text = fl_value_get_string(text_val);
      }
    }
    if (text != nullptr) {
      if (!clipboard_klipper_set(text)) {
        GtkClipboard* cb = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        gtk_clipboard_set_text(cb, text, -1);
      }
    }
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(fl_value_new_bool(true)));
    fl_method_call_respond(method_call, response, nullptr);
  } else if (g_strcmp0(method, "writeFiles") == 0) {
    bool written = false;
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* paths_val = fl_value_lookup_string(args, "paths");
      if (paths_val != nullptr &&
          fl_value_get_type(paths_val) == FL_VALUE_TYPE_LIST) {
        GString* uri_list = g_string_new(nullptr);
        GString* gnome_list = g_string_new("copy\n");
        gboolean any = FALSE;
        size_t count = fl_value_get_length(paths_val);
        for (size_t i = 0; i < count; i++) {
          FlValue* item = fl_value_get_list_value(paths_val, i);
          if (item == nullptr || fl_value_get_type(item) != FL_VALUE_TYPE_STRING) {
            continue;
          }
          const gchar* path = fl_value_get_string(item);
          if (path == nullptr || *path == '\0') continue;
          gchar* uri = g_filename_to_uri(path, nullptr, nullptr);
          if (uri == nullptr) continue;
          g_string_append(uri_list, uri);
          g_string_append(uri_list, "\r\n");
          g_string_append(gnome_list, uri);
          g_string_append(gnome_list, "\n");
          g_free(uri);
          any = TRUE;
        }
        if (any) {
          ClipboardFileData* data = g_new0(ClipboardFileData, 1);
          data->uri_list = g_string_free(uri_list, FALSE);
          data->gnome_list = g_string_free(gnome_list, FALSE);
          static const GtkTargetEntry targets[] = {
              {(gchar*)"text/uri-list", 0, 0},
              {(gchar*)"x-special/gnome-copied-files", 0, 1},
          };
          GtkClipboard* cb = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
          written = gtk_clipboard_set_with_data(
              cb, targets, G_N_ELEMENTS(targets), clipboard_file_get_cb,
              clipboard_file_clear_cb, data);
          if (!written) clipboard_file_clear_cb(cb, data);
        } else {
          g_string_free(uri_list, TRUE);
          g_string_free(gnome_list, TRUE);
        }
      }
    }
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_success_response_new(fl_value_new_bool(written)));
    fl_method_call_respond(method_call, response, nullptr);
  } else {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(method_call, response, nullptr);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 520, 720);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "hyperconnect_flutter");

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  self->clipboard_channel = fl_method_channel_new(
      messenger, "hyperconnect_flutter/clipboard",
      FL_METHOD_CODEC(fl_standard_method_codec_new()));
  fl_method_channel_set_method_call_handler(
      self->clipboard_channel, clipboard_method_call_cb, nullptr, nullptr);

  self->drop_channel = fl_method_channel_new(
      messenger, "hyperconnect_flutter/drop",
      FL_METHOD_CODEC(fl_standard_method_codec_new()));
  static GtkTargetEntry drop_targets[] = {
      {(gchar*)"text/uri-list", 0, 0},
      {(gchar*)"application/vnd.portal.filetransfer", 0, 1},
      {(gchar*)"text/plain;charset=utf-8", 0, 2},
      {(gchar*)"UTF8_STRING", 0, 3},
  };
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, drop_targets,
                    G_N_ELEMENTS(drop_targets), GDK_ACTION_COPY);
  g_signal_connect(GTK_WIDGET(view), "drag-data-received",
                   G_CALLBACK(drop_data_received_cb), self);
  g_signal_connect(GTK_WIDGET(view), "drag-motion",
                   G_CALLBACK(drop_motion_cb), self);
  g_signal_connect(GTK_WIDGET(view), "drag-leave",
                   G_CALLBACK(drop_leave_cb), self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->clipboard_channel);
  g_clear_object(&self->drop_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->clipboard_channel = nullptr;
  self->drop_channel = nullptr;
  self->drop_hover = FALSE;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
