import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';
import '../providers/player_provider.dart';

/// Look of the mini widget.
enum MiniStyle { dark, light, glass }

/// Layout of the mini widget; double-click cycles through them.
enum MiniSize {
  compact(Size(400, 96)),
  wide(Size(480, 250)),
  square(Size(300, 380));

  final Size size;
  const MiniSize(this.size);
}

/// Desktop-only (Windows/Linux/macOS) integration:
///  * system media controls (Windows media overlay / media keys),
///  * the frameless always-on-top "mini widget" window.
///
/// Never created on Android/iOS/web.
class DesktopIntegration extends ChangeNotifier {
  static bool get supported =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  static const _channel = MethodChannel('offmusic/media_controls');
  static const _prefStyle = 'mini_style';
  static const _prefSize = 'mini_size';

  final PlayerProvider _player;

  bool _mini = false;
  MiniStyle _style = MiniStyle.dark;
  MiniSize _miniSize = MiniSize.wide;
  Size? _normalSize;
  Offset? _normalPos;
  bool _wasMaximized = false;

  // What was last pushed to the system overlay.
  String? _sentSongId;
  String? _sentState;
  int _sentPosMs = 0;

  DesktopIntegration(this._player) {
    _player.addListener(_onPlayer);
    if (Platform.isWindows || Platform.isLinux) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'button') _onButton(call.arguments as String?);
      });
    }
    SharedPreferences.getInstance().then((p) {
      final i = p.getInt(_prefStyle);
      if (i != null && i >= 0 && i < MiniStyle.values.length) {
        _style = MiniStyle.values[i];
        notifyListeners();
      }
      final j = p.getInt(_prefSize);
      if (j != null && j >= 0 && j < MiniSize.values.length) {
        _miniSize = MiniSize.values[j];
        notifyListeners();
      }
    });
  }

  bool get mini => _mini;
  MiniStyle get style => _style;
  MiniSize get miniSize => _miniSize;

  // ------------------------------------------------------- media overlay

  void _onButton(String? button) {
    switch (button) {
      case 'play':
        if (!_player.isPlaying) _player.togglePlay();
      case 'pause':
      case 'stop':
        if (_player.isPlaying) _player.togglePlay();
      case 'next':
        _player.skipNext();
      case 'previous':
        _player.skipPrevious();
    }
  }

  void _onPlayer() {
    if (!Platform.isWindows && !Platform.isLinux) return;
    final song = _player.currentSong;
    if (song?.id != _sentSongId) {
      _sentSongId = song?.id;
      _sentState = null;
      if (song != null) {
        _call('setMetadata', {
          'title': song.title,
          'artist': song.artist,
          'album': song.album,
          'thumbnail': song.thumbnailUrl,
        });
      }
    }
    final state = song == null
        ? 'closed'
        : (_player.isPlaying || _player.isLoading ? 'playing' : 'paused');
    final posMs = _player.position.inMilliseconds;
    // Windows extrapolates the position while playing, so only push on state
    // changes and seeks.
    final seeked = (posMs - _sentPosMs).abs() > 2500;
    _sentPosMs = posMs;
    if (state != _sentState || seeked) {
      _sentState = state;
      _call('setState', {
        'state': state,
        'positionMs': posMs,
        'durationMs': _player.duration.inMilliseconds,
      });
    }
  }

  void _call(String method, Map<String, Object?> args) {
    _channel.invokeMethod(method, args).catchError((_) {});
  }

  // ----------------------------------------------------------- mini mode

  Future<void> setStyle(MiniStyle s) async {
    _style = s;
    notifyListeners();
    (await SharedPreferences.getInstance()).setInt(_prefStyle, s.index);
  }

  Future<void> cycleStyle() =>
      setStyle(MiniStyle.values[(_style.index + 1) % MiniStyle.values.length]);

  Future<void> toggleMini() => _mini ? exitMini() : enterMini();

  Future<void> cycleSize() async {
    _miniSize = MiniSize.values[(_miniSize.index + 1) % MiniSize.values.length];
    (await SharedPreferences.getInstance()).setInt(_prefSize, _miniSize.index);
    if (_mini) {
      await windowManager.setSize(_miniSize.size);
      notifyListeners();
    }
  }

  Future<void> enterMini() async {
    if (_mini) return;
    _wasMaximized = await windowManager.isMaximized();
    if (_wasMaximized) await windowManager.unmaximize();
    _normalSize = await windowManager.getSize();
    _normalPos = await windowManager.getPosition();
    await windowManager.setMinimumSize(const Size(200, 80));
    await windowManager.setAsFrameless();
    await windowManager.setBackgroundColor(Colors.transparent);
    if (Platform.isMacOS) await windowManager.setHasShadow(false);
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setSkipTaskbar(true);
    // The first resize right after dropping the frame is sometimes ignored on
    // Windows, so apply it again once the frame change has settled.
    await windowManager.setSize(_miniSize.size);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    await windowManager.setSize(_miniSize.size);
    _mini = true;
    notifyListeners();
  }

  Future<void> exitMini() async {
    if (!_mini) return;
    _mini = false;
    notifyListeners();
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setSkipTaskbar(false);
    // setAsFrameless hides the macOS title bar (traffic lights); bring it back.
    if (Platform.isMacOS) {
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    }
    if (Platform.isMacOS) await windowManager.setHasShadow(true);
    await windowManager.setBackgroundColor(const Color(0xFF0D0D0D));
    await windowManager.setMinimumSize(const Size(400, 400));
    if (_normalSize != null) await windowManager.setSize(_normalSize!);
    if (_normalPos != null) await windowManager.setPosition(_normalPos!);
    if (_wasMaximized) await windowManager.maximize();
  }

  @override
  void dispose() {
    _player.removeListener(_onPlayer);
    super.dispose();
  }
}
