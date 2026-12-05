#ifndef RUNNER_MEDIA_CONTROLS_H_
#define RUNNER_MEDIA_CONTROLS_H_

#include <flutter/binary_messenger.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>

// Window message posted from the SMTC button callback (which runs on a
// worker thread) so the event can be delivered on the platform thread.
constexpr UINT kMediaButtonMessage = WM_APP + 41;

// Windows System Media Transport Controls: the media overlay (volume flyout,
// lock screen, Bluetooth / keyboard media keys) with play, pause, next and
// previous buttons. Exposed to Dart over the "offmusic/media_controls" channel.
class MediaControls {
 public:
  MediaControls(HWND window, flutter::BinaryMessenger* messenger);
  ~MediaControls();

  // Called by the window procedure for kMediaButtonMessage.
  void HandleButtonMessage(WPARAM button);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_MEDIA_CONTROLS_H_
