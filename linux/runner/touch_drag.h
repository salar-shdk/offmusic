#ifndef FLUTTER_TOUCH_DRAG_H_
#define FLUTTER_TOUCH_DRAG_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Registers the "offmusic/touch_drag" channel. Its "releaseTouch" method ends
// the active touch in Flutter after a window drag takes over the input.
void touch_drag_init(FlBinaryMessenger* messenger);

#endif  // FLUTTER_TOUCH_DRAG_H_
