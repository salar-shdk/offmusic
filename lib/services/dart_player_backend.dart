import 'dart:async';
import 'dart:convert' show LineSplitter;
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:just_audio/just_audio.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Pure-Dart playback used on platforms without the native Android/iOS
/// player (Windows, Linux, macOS). Emits events in the same map format the
/// native EventChannel produces so [AudioPlayerService] can treat both alike.
class DartPlayerBackend {
  final AudioPlayer _player = AudioPlayer();
  final _events = StreamController<dynamic>.broadcast();
  final List<StreamSubscription> _subs = [];

  String? _videoId;
  Map<String, dynamic> _meta = const {};
  bool _loading = false;
  Duration _lastEmitPosition = Duration.zero;
  bool _completedHandled = false;

  Stream<dynamic> get events => _events.stream;

  DartPlayerBackend() {
    _subs.add(_player.playerStateStream.listen(_onPlayerState));
    _subs.add(_player.positionStream.listen((pos) {
      if ((pos - _lastEmitPosition).abs() >= const Duration(milliseconds: 500)) {
        _emit();
      }
    }));
    _subs.add(_player.durationStream.listen((_) => _emit()));
    _subs.add(_player.playbackEventStream.listen((_) {}, onError: (Object e, _) {
      _loading = false;
      _events.add({'error': e.toString()});
    }));
  }

  void _onPlayerState(PlayerState s) {
    final state = s.processingState;
    if (state == ProcessingState.completed) {
      if (!_completedHandled) {
        _completedHandled = true;
        _emit(playing: false);
        _events.add({'command': 'songEnded'});
      }
      return;
    }
    if (state == ProcessingState.ready) _loading = false;
    _emit();
  }

  void _emit({bool? playing}) {
    if (_events.isClosed) return;
    final state = _player.processingState;
    _lastEmitPosition = _player.position;
    _events.add({
      'isPlaying': playing ?? _player.playing,
      'isLoading': _loading ||
          state == ProcessingState.loading ||
          state == ProcessingState.buffering,
      'position': _player.position.inMilliseconds,
      'duration': _durationMs(),
      'videoId': _videoId,
      'title': _meta['title'],
      'artist': _meta['artist'],
      'thumbnailUrl': _meta['thumbnailUrl'],
    });
  }

  /// The player's duration, unless it disagrees with the song's known length
  /// by more than 10%: AVPlayer reports DASH m4a files (what yt-dlp writes
  /// without ffmpeg) at about twice their real length.
  int _durationMs() {
    final player = _player.duration?.inMilliseconds ?? 0;
    final known = (_meta['durationMs'] as num?)?.toInt() ?? 0;
    if (known <= 0) return player;
    if (player <= 0 || (player - known).abs() > known ~/ 10) return known;
    return player;
  }

  /// Plays either a local [filePath] or a remote [streamUrl].
  Future<void> play(Map<String, dynamic> meta,
      {String? filePath, String? streamUrl}) async {
    _meta = meta;
    _videoId = meta['videoId'] as String?;
    _completedHandled = false;
    _loading = true;
    _emit(playing: false);
    try {
      if (filePath != null) {
        await _player.setFilePath(filePath);
      } else if (streamUrl != null) {
        await _player.setUrl(streamUrl);
      } else {
        throw StateError('No audio source');
      }
      await _player.play();
    } catch (e) {
      _loading = false;
      _events.add({'error': e.toString()});
    }
  }

  Future<void> pause() => _player.pause();
  Future<void> resume() async {
    if (_player.processingState == ProcessingState.completed) {
      _completedHandled = false;
      await _player.seek(Duration.zero);
    }
    unawaited(_player.play());
  }

  Future<void> seek(Duration position) => _player.seek(position);

  /// Downloads an audio stream of [videoId] into [destPath] with
  /// youtube_explode's own stream client (direct InnerTube URLs are cut off
  /// with HTTP 403 after ~1 MiB without a PO token, so they can't be fetched
  /// by hand).
  ///
  /// YouTube lets an Android-style client fetch only one stream per manifest
  /// and stalls the rest, and some clients fail on some videos. So each
  /// attempt gets a fresh manifest from the next client and a short stall
  /// timeout. Written to a `.part` file and renamed on completion so a
  /// partial download is never seen as cached.
  Future<void> download(String videoId, String destPath) async {
    final ytdlp = await _findYtDlp();
    if (ytdlp != null) {
      try {
        await _downloadWithYtDlp(ytdlp, videoId, destPath);
        return;
      } catch (e) {
        debugPrint('[DartPlayer] yt-dlp failed, falling back: $e');
      }
    }
    await _downloadWithExplode(videoId, destPath);
  }

  /// yt-dlp next to the app (bundled), else on PATH. Null if not found.
  Future<String?> _findYtDlp() async {
    final exeName = Platform.isWindows ? 'yt-dlp.exe' : 'yt-dlp';
    final bundled = File(
        '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}$exeName');
    if (await bundled.exists()) return bundled.path;
    // Apps opened from Finder/Dock on macOS don't inherit the shell PATH.
    if (Platform.isMacOS) {
      for (final dir in ['/opt/homebrew/bin', '/usr/local/bin']) {
        final f = File('$dir/$exeName');
        if (await f.exists()) return f.path;
      }
    }
    try {
      final r = await Process.run(exeName, ['--version']);
      if (r.exitCode == 0) return exeName;
    } catch (_) {}
    return null;
  }

  /// yt-dlp tracks YouTube's changes (PO tokens, signature rotation) far
  /// more closely than any pure-Dart library, so it is the preferred source.
  Future<void> _downloadWithYtDlp(
      String exe, String videoId, String destPath) async {
    // yt-dlp picks the extension itself (m4a/webm), so give it a template
    // and find the result afterwards.
    final dir = File(destPath).parent;
    final prefix = '${File(destPath).uri.pathSegments.last}.dl';
    Future<void> cleanup() async {
      await for (final e in dir.list()) {
        if (e is File && e.uri.pathSegments.last.startsWith(prefix)) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    }

    try {
      await dir.create(recursive: true);
      await cleanup();
      final r = await Process.run(exe, [
        '-f', 'bestaudio[ext=m4a]/bestaudio',
        '--no-playlist',
        '--no-part',
        '--no-progress',
        '--no-warnings',
        '-o', '${dir.path}${Platform.pathSeparator}$prefix.%(ext)s',
        'https://www.youtube.com/watch?v=$videoId',
      ]).timeout(const Duration(minutes: 3));
      File? result;
      await for (final e in dir.list()) {
        if (e is File && e.uri.pathSegments.last.startsWith(prefix)) {
          result = e;
        }
      }
      if (r.exitCode != 0 || result == null || await result.length() == 0) {
        final errLines = const LineSplitter().convert('${r.stderr}'.trim());
        throw ProcessException(exe, const [],
            errLines.isEmpty ? 'no output' : errLines.last, r.exitCode);
      }
      await result.rename(destPath);
    } catch (e) {
      await cleanup();
      rethrow;
    }
  }

  Future<void> _downloadWithExplode(String videoId, String destPath) async {
    final yt = YoutubeExplode();
    final tmp = File('$destPath.part');
    Object? lastError;
    try {
      await tmp.parent.create(recursive: true);
      for (final client in [
        YoutubeApiClient.android,
        YoutubeApiClient.androidVr,
        YoutubeApiClient.tv,
      ]) {
        try {
          final manifest = await yt.videos.streamsClient
              .getManifest(videoId,
                  ytClients: [client], requireWatchPage: false)
              .timeout(const Duration(seconds: 25));
          final all = manifest.audioOnly.toList()
            ..sort((a, b) =>
                b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond));
          if (all.isEmpty) throw StateError('No audio streams');
          final mp4 =
              all.where((s) => s.codec.mimeType.contains('mp4')).toList();
          final info = (mp4.isNotEmpty ? mp4 : all).first;
          final sink = tmp.openWrite();
          final int received;
          try {
            received = await _copyWithStallTimeout(
              yt.videos.streamsClient.get(info),
              sink,
              const Duration(seconds: 12),
            );
          } finally {
            await sink.close();
          }
          if (received < info.size.totalBytes) {
            throw HttpException(
                'Incomplete download ($received/${info.size.totalBytes})');
          }
          await tmp.rename(destPath);
          return;
        } catch (e) {
          lastError = e;
          debugPrint('[DartPlayer] client failed for $videoId: $e');
        }
      }
      throw lastError ?? StateError('Download failed');
    } catch (e) {
      debugPrint('[DartPlayer] download failed: $e');
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    } finally {
      yt.close();
    }
  }

  /// Copies [src] into [sink]. If no data arrives for [stall] the copy fails
  /// with a [TimeoutException] *without* waiting for the source to wind down:
  /// cancelling youtube_explode's generator-based stream blocks until its
  /// pending HTTP request returns, which for a stalled stream is never, so
  /// `Stream.timeout` alone would hang forever.
  Future<int> _copyWithStallTimeout(
      Stream<List<int>> src, IOSink sink, Duration stall) {
    final done = Completer<int>();
    var received = 0;
    Timer? timer;
    late final StreamSubscription<List<int>> sub;
    void fail(Object e) {
      if (done.isCompleted) return;
      timer?.cancel();
      unawaited(sub.cancel().catchError((_) {}));
      done.completeError(e);
    }

    void arm() {
      timer?.cancel();
      timer = Timer(stall, () => fail(TimeoutException('Stream stalled', stall)));
    }

    sub = src.listen(
      (d) {
        received += d.length;
        sink.add(d);
        arm();
      },
      onError: fail,
      onDone: () {
        timer?.cancel();
        if (!done.isCompleted) done.complete(received);
      },
      cancelOnError: true,
    );
    arm();
    return done.future;
  }

  Future<void> dispose() async {
    for (final s in _subs) {
      await s.cancel();
    }
    await _player.dispose();
    await _events.close();
  }
}

/// Drop-in for the player [MethodChannel]: on Android/iOS every call goes to
/// the native player unchanged; on desktop the few playback calls are served
/// by [DartPlayerBackend] and the rest (Android Auto etc.) are ignored.
class PlayerChannel {
  final MethodChannel _native;
  final DartPlayerBackend? _dart;
  PlayerChannel(this._native, this._dart);

  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    final dart = _dart;
    if (dart == null) return _native.invokeMethod<T>(method, arguments);
    final args = arguments as Map?;
    switch (method) {
      case 'play':
        await dart.play(
          Map<String, dynamic>.from(args!),
          filePath: args['filePath'] as String?,
          streamUrl: args['streamUrl'] as String?,
        );
      case 'pause':
        await dart.pause();
      case 'resume':
        await dart.resume();
      case 'seek':
        await dart.seek(Duration(milliseconds: args!['positionMs'] as int));
      case 'downloadAudio':
        await dart.download(args!['videoId'] as String, args['destPath'] as String);
    }
    return null;
  }
}
