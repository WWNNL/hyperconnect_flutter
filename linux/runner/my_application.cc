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
  gtk_window_set_default_size(window, 1280, 720);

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

static void my_application_init(MyApplication* self) { self->clipboard_channel = nullptr; }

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
