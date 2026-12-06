#include "touch_drag.h"

#include <cstring>

// Once a window move-drag starts, the compositor owns the input and the app
// never receives the touch-end. Flutter then thinks the finger is still down
// and touch stops working. window_manager fakes a button-release for the same
// problem with the mouse; this does it for touch.

static GtkWidget* g_touch_widget = nullptr;
static GdkEvent* g_active_touch = nullptr;
static FlMethodChannel* g_channel = nullptr;

static gboolean on_touch_event(GSignalInvocationHint*, guint,
                               const GValue* values, gpointer) {
  GdkEvent* event = static_cast<GdkEvent*>(g_value_get_boxed(values + 1));
  if (event->type == GDK_TOUCH_BEGIN) {
    g_clear_pointer(&g_active_touch, gdk_event_free);
    g_active_touch = gdk_event_copy(event);
    g_touch_widget = GTK_WIDGET(g_value_get_object(values));
  } else if ((event->type == GDK_TOUCH_END ||
              event->type == GDK_TOUCH_CANCEL) &&
             g_active_touch &&
             g_active_touch->touch.sequence == event->touch.sequence) {
    g_clear_pointer(&g_active_touch, gdk_event_free);
  }
  return TRUE;
}

static void release_touch() {
  if (!g_active_touch || !g_touch_widget) return;
  GdkEvent* end = gdk_event_copy(g_active_touch);
  end->type = GDK_TOUCH_END;
  gboolean handled;
  g_signal_emit_by_name(g_touch_widget, "touch-event", end, &handled);
  gdk_event_free(end);
}

static void on_method_call(FlMethodChannel*, FlMethodCall* call, gpointer) {
  if (strcmp(fl_method_call_get_name(call), "releaseTouch") == 0) {
    release_touch();
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

void touch_drag_init(FlBinaryMessenger* messenger) {
  g_signal_add_emission_hook(g_signal_lookup("touch-event", GTK_TYPE_WIDGET),
                             0, on_touch_event, nullptr, nullptr);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_channel = fl_method_channel_new(messenger, "offmusic/touch_drag",
                                    FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(g_channel, on_method_call, nullptr,
                                            nullptr);
}
