#include "touch_drag.h"

#include <gdk/gdk.h>

// Stored details from the most-recent GDK_BUTTON_PRESS or GDK_TOUCH_BEGIN.
// Shared between the event filter and the method-channel handler.
struct DragEvent {
  GdkDevice* device    = nullptr;
  gint       root_x    = 0;
  gint       root_y    = 0;
  guint32    time      = GDK_CURRENT_TIME;
  guint      button    = 1;
  GtkWindow* window    = nullptr;
};

static DragEvent g_drag_ev;

// GDK window event filter — installed on the FlView's GDK window so we see
// every raw event before GTK dispatches it.
static GdkFilterReturn drag_event_filter(GdkXEvent* xevent,
                                         GdkEvent*  event,
                                         gpointer   data) {
  (void)xevent;
  (void)data;
  if (event->type == GDK_BUTTON_PRESS) {
    GdkEventButton* ev  = reinterpret_cast<GdkEventButton*>(event);
    // Prefer the source device (the physical touch/pen device) over the
    // logical pointer device that window_manager always uses via
    // gdk_seat_get_pointer().  On Wayland the source device carries the
    // correct implicit serial that xdg_toplevel_move requires.
    GdkDevice* src = gdk_event_get_source_device(event);
    g_drag_ev.device = src ? src : gdk_event_get_device(event);
    g_drag_ev.root_x = static_cast<gint>(ev->x_root);
    g_drag_ev.root_y = static_cast<gint>(ev->y_root);
    g_drag_ev.time   = ev->time;
    g_drag_ev.button = ev->button;
  } else if (event->type == GDK_TOUCH_BEGIN) {
    GdkEventTouch* ev   = reinterpret_cast<GdkEventTouch*>(event);
    GdkDevice* src = gdk_event_get_source_device(event);
    g_drag_ev.device = src ? src : gdk_event_get_device(event);
    g_drag_ev.root_x = static_cast<gint>(ev->x_root);
    g_drag_ev.root_y = static_cast<gint>(ev->y_root);
    g_drag_ev.time   = ev->time;
    g_drag_ev.button = 1;
  }
  return GDK_FILTER_CONTINUE;
}

// Method-channel handler for "offmusic/touch_drag".
static void touch_drag_method_call(FlMethodChannel* channel,
                                   FlMethodCall*    method_call,
                                   gpointer         user_data) {
  (void)channel;
  (void)user_data;

  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(fl_method_call_get_name(method_call), "startDrag") == 0) {
    if (g_drag_ev.device && g_drag_ev.window) {
      GdkWindow* gdk_win =
          gtk_widget_get_window(GTK_WIDGET(g_drag_ev.window));
      if (gdk_win) {
        gdk_window_begin_move_drag_for_device(gdk_win,
                                              g_drag_ev.device,
                                              static_cast<gint>(g_drag_ev.button),
                                              g_drag_ev.root_x,
                                              g_drag_ev.root_y,
                                              g_drag_ev.time);
      }
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(
        fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

void touch_drag_init(FlBinaryMessenger* messenger,
                     GtkWindow*         window,
                     GtkWidget*         view) {
  g_drag_ev.window = window;

  // Install the event filter on the view's GDK window so we capture both
  // mouse and touch press events before GTK dispatches them.
  GdkWindow* gdk_win = gtk_widget_get_window(view);
  if (gdk_win) {
    gdk_window_add_filter(gdk_win, drag_event_filter, nullptr);
  }

  // Ensure the widget receives touch events (not just pointer emulation).
  gtk_widget_add_events(view,
                        GDK_BUTTON_PRESS_MASK |
                        GDK_TOUCH_MASK);

  // Register the method channel.
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel =
      fl_method_channel_new(messenger,
                            "offmusic/touch_drag",
                            FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel,
                                            touch_drag_method_call,
                                            nullptr,
                                            nullptr);
  // Keep channel alive (fl_method_channel_new returns a ref we must hold).
  g_object_ref(channel);
}
