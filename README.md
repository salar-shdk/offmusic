<p align="center">
  <img width="300" height="300" alt="off_music_icon" src="https://github.com/user-attachments/assets/fb71d5b6-71ac-4e72-9950-ab05ef5f6465" />
</p>
<h1 align="center">offmusic</h1>

<p align="center">
  <a href="https://github.com/salar-shdk/offmusic/releases">
    <img src="https://img.shields.io/github/v/release/salar-shdk/offmusic?label=download" alt="Download">
  </a>
  <a href="https://buymeacoffee.com/salar_shdk">
    <img src="https://img.shields.io/badge/Buy%20me%20a%20coffee-☕-yellow" alt="Buy Me a Coffee">
  </a>
</p>

<p align="center">
  <b>Free music, no account, no ads.</b><br>
  Android · iPhone · Mac · Windows · Linux
</p>

---

offmusic is a free, open-source music player. Search for any song, play it, and keep it on your device to listen offline later.

There is nothing to sign up for. Your library lives on your device and is never sent anywhere.

## Download

Get the latest version for your device from the **[Releases page](https://github.com/salar-shdk/offmusic/releases)**.

- **Android:** download the `.apk` file and open it.
- **Mac, Windows, Linux:** download the file for your system and install it like any other app.
- **iPhone:** not on the App Store yet. You can build it yourself with Xcode (see [Building](#building)).

## What it does

**Play anything.** Search for songs, albums and artists, and start listening right away.

**Listen offline.** Songs are saved to your device as you play them, so they keep working without internet.

**Your own library.** Like songs, albums and artists, and make your own playlists.

**Lyrics that follow along.** Open the lyrics while a song plays and they scroll with the music.

**Never run out of music.** When you play a song, offmusic lines up similar songs after it.

**A tiny player on your desktop.** On a computer, shrink offmusic into a small widget that floats above your other windows.

**In the car.** On Android, offmusic works with Android Auto.

**Keep your library safe.** Back up your library to a file and bring it to another device.

## Screenshots

### Phone

<p align="center">
  <img src="docs/screenshots/mobile_home.png" alt="Home" width="200">
  <img src="docs/screenshots/mobile_search.png" alt="Search" width="200">
  <img src="docs/screenshots/mobile_now_playing.png" alt="Now playing" width="200">
  <img src="docs/screenshots/mobile_lyrics.png" alt="Lyrics" width="200">
</p>
<p align="center">
  <img src="docs/screenshots/mobile_library.png" alt="Library" width="200">
  <img src="docs/screenshots/mobile_settings.png" alt="Settings" width="200">
</p>

### Desktop

<p align="center">
  <img src="docs/screenshots/desktop_home.png" alt="Home on desktop" width="800">
</p>
<p align="center">
  <img src="docs/screenshots/desktop_now_playing.png" alt="Now playing with lyrics on desktop" width="400">
  <img src="docs/screenshots/desktop_search.png" alt="Search on desktop" width="400">
</p>
<p align="center">
  <img src="docs/screenshots/desktop_library.png" alt="Library on desktop" width="400">
</p>

### Desktop widget

Pick a dark or light style, and switch between a wide, square or slim size. Double-click the widget to change its size.

<p align="center">
  <img src="docs/screenshots/widget_dark.png" alt="Dark widget" width="380">
  <img src="docs/screenshots/widget_light.png" alt="Light widget" width="380">
</p>
<p align="center">
  <img src="docs/screenshots/widget_square.png" alt="Square widget" width="240">
  <img src="docs/screenshots/widget_compact.png" alt="Slim widget" width="400">
</p>

## Support the project

offmusic is made in spare time and is free for everyone. If you enjoy it, you can [buy the author a coffee](https://buymeacoffee.com/salar_shdk). ☕

## Privacy

offmusic does not collect any personal data. Your library and settings stay on your device. Music comes straight from YouTube.

## Building

offmusic is built with [Flutter](https://flutter.dev).

```bash
git clone https://github.com/salar-shdk/offmusic.git
cd offmusic
flutter pub get
flutter run
```

To build a release for a specific platform:

```bash
flutter build apk --release     # Android
flutter build macos --release   # Mac
flutter build windows --release # Windows
flutter build linux --release   # Linux
flutter build ios --release     # iPhone (needs Xcode and a signing team)
```

<details>
<summary>How it is put together</summary>

| Part | Technology |
|---|---|
| App | Flutter (Dart), Provider |
| Audio on Android | ExoPlayer |
| Audio on iPhone and desktop | just_audio |
| Music data | YouTube Music |
| Lyrics | lrclib.net |
| Storage | SQLite |

```
lib/
├── models/      # Song, Album, Artist, Playlist
├── services/    # YouTube, audio, cache, database, lyrics
├── providers/   # Player, library, home, search
├── screens/     # Home, Search, Library, Album, Artist, Settings
├── widgets/     # Mini player, song tiles, Now Playing, desktop widget
└── theme/
```

</details>

## License

MIT, see [LICENSE](LICENSE).

---

Developed by [Amirsalar Darvishpour](https://github.com/salar-shdk)
