#ifndef FLUTTER_TOUCH_DRAG_H_
#define FLUTTER_TOUCH_DRAG_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Registers a GDK event filter on `view` that records the input device and
// screen-global coordinates from every GDK_BUTTON_PRESS / GDK_TOUCH_BEGIN
// event.  Also registers a MethodChannel "offmusic/touch_drag" with a
// "startDrag" method: when Flutter calls it, the stored device is used to
// invoke gdk_window_begin_move_drag_for_device() on `window`, initiating a
// native window-move drag with the correct device (touch or pointer).
//
// Must be called after the window and view are both realized.
void touch_drag_init(FlBinaryMessenger* messenger,
                     GtkWindow*         window,
                     GtkWidget*         view);

#endif  // FLUTTER_TOUCH_DRAG_H_
