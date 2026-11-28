#include "media_controls.h"

#include <systemmediatransportcontrolsinterop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Media.h>
#include <winrt/Windows.Storage.Streams.h>

#include <string>

using namespace winrt::Windows::Media;
using winrt::Windows::Foundation::TimeSpan;
using winrt::Windows::Foundation::Uri;
using winrt::Windows::Storage::Streams::RandomAccessStreamReference;

namespace {

enum Button : WPARAM { kPlay = 1, kPause, kNext, kPrevious, kStop };

std::wstring Widen(const std::string& s) {
  if (s.empty()) return L"";
  int n = ::MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
  std::wstring w(n, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
  return w;
}

std::string GetString(const flutter::EncodableMap& m, const char* key) {
  auto it = m.find(flutter::EncodableValue(key));
  if (it == m.end()) return "";
  if (auto* s = std::get_if<std::string>(&it->second)) return *s;
  return "";
}

int64_t GetInt(const flutter::EncodableMap& m, const char* key) {
  auto it = m.find(flutter::EncodableValue(key));
  if (it == m.end()) return 0;
  if (auto* i = std::get_if<int32_t>(&it->second)) return *i;
  if (auto* l = std::get_if<int64_t>(&it->second)) return *l;
  return 0;
}

}  // namespace

struct MediaControls::Impl {
  SystemMediaTransportControls smtc{nullptr};
  winrt::event_token token;
};

MediaControls::MediaControls(HWND window, flutter::BinaryMessenger* messenger)
    : impl_(std::make_unique<Impl>()) {
  try {
    auto interop = winrt::get_activation_factory<SystemMediaTransportControls,
                                                 ISystemMediaTransportControlsInterop>();
    winrt::check_hresult(interop->GetForWindow(
        window, winrt::guid_of<SystemMediaTransportControls>(),
        winrt::put_abi(impl_->smtc)));
    auto& smtc = impl_->smtc;
    smtc.IsEnabled(true);
    smtc.IsPlayEnabled(true);
    smtc.IsPauseEnabled(true);
    smtc.IsNextEnabled(true);
    smtc.IsPreviousEnabled(true);
    smtc.PlaybackStatus(MediaPlaybackStatus::Closed);
    impl_->token = smtc.ButtonPressed(
        [window](SystemMediaTransportControls const&,
                 SystemMediaTransportControlsButtonPressedEventArgs const& args) {
          WPARAM b = 0;
          switch (args.Button()) {
            case SystemMediaTransportControlsButton::Play: b = kPlay; break;
            case SystemMediaTransportControlsButton::Pause: b = kPause; break;
            case SystemMediaTransportControlsButton::Next: b = kNext; break;
            case SystemMediaTransportControlsButton::Previous: b = kPrevious; break;
            case SystemMediaTransportControlsButton::Stop: b = kStop; break;
            default: return;
          }
          ::PostMessage(window, kMediaButtonMessage, b, 0);
        });
  } catch (...) {
    impl_->smtc = nullptr;
  }

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "offmusic/media_controls",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        auto& smtc = impl_->smtc;
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
        if (!smtc || !args) {
          result->Success();
          return;
        }
        try {
          if (call.method_name() == "setMetadata") {
            auto updater = smtc.DisplayUpdater();
            updater.Type(MediaPlaybackType::Music);
            auto music = updater.MusicProperties();
            music.Title(Widen(GetString(*args, "title")));
            music.Artist(Widen(GetString(*args, "artist")));
            music.AlbumTitle(Widen(GetString(*args, "album")));
            auto thumb = GetString(*args, "thumbnail");
            if (!thumb.empty()) {
              updater.Thumbnail(RandomAccessStreamReference::CreateFromUri(
                  Uri(Widen(thumb))));
            }
            updater.Update();
          } else if (call.method_name() == "setState") {
            auto state = GetString(*args, "state");
            smtc.PlaybackStatus(state == "playing"   ? MediaPlaybackStatus::Playing
                                : state == "paused"  ? MediaPlaybackStatus::Paused
                                : state == "stopped" ? MediaPlaybackStatus::Stopped
                                                     : MediaPlaybackStatus::Closed);
            SystemMediaTransportControlsTimelineProperties tl;
            tl.StartTime(TimeSpan{0});
            tl.MinSeekTime(TimeSpan{0});
            int64_t dur = GetInt(*args, "durationMs");
            tl.EndTime(TimeSpan{dur * 10000});
            tl.MaxSeekTime(TimeSpan{dur * 10000});
            tl.Position(TimeSpan{GetInt(*args, "positionMs") * 10000});
            smtc.UpdateTimelineProperties(tl);
          }
        } catch (...) {
        }
        result->Success();
      });
}

MediaControls::~MediaControls() {
  if (impl_->smtc) {
    try {
      impl_->smtc.ButtonPressed(impl_->token);
      impl_->smtc.IsEnabled(false);
    } catch (...) {
    }
  }
}

void MediaControls::HandleButtonMessage(WPARAM button) {
  const char* name = nullptr;
  switch (button) {
    case kPlay: name = "play"; break;
    case kPause: name = "pause"; break;
    case kNext: name = "next"; break;
    case kPrevious: name = "previous"; break;
    case kStop: name = "stop"; break;
  }
  if (name && channel_) {
    channel_->InvokeMethod(
        "button", std::make_unique<flutter::EncodableValue>(std::string(name)));
  }
}
