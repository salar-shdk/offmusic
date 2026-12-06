#ifndef FLUTTER_MPRIS_H_
#define FLUTTER_MPRIS_H_

#include <flutter_linux/flutter_linux.h>

// Registers the MPRIS 2 D-Bus service (org.mpris.MediaPlayer2.offmusic) and
// the Flutter MethodChannel "offmusic/media_controls" so desktop shells
// (GNOME Shell, KDE, waybar, playerctl, …) can display media controls.
//
// Channel protocol matches the Windows media_controls plugin:
//   Flutter → native:
//     "setMetadata" {title, artist, album, thumbnail}
//     "setState"    {state:"playing"|"paused"|"stopped"|"closed",
//                   positionMs, durationMs}
//   Native → Flutter:
//     "button"  "play" | "pause" | "next" | "previous" | "stop"
//
// Must be called on the main thread after fl_register_plugins().
// Returns TRUE on success; FALSE if D-Bus is unavailable (graceful degradation).
gboolean mpris_init(FlBinaryMessenger* messenger);

#endif  // FLUTTER_MPRIS_H_
