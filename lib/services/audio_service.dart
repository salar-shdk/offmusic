import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/song.dart';
import '../models/lyrics.dart';
import 'cache_service.dart';
import 'dart_player_backend.dart';
import 'database_service.dart';
import 'logger_service.dart';

enum RepeatMode { none, all, one }

class PlayerState {
  final Song? currentSong;
  final List<Song> queue;
  final int queueIndex;
  final bool isPlaying;
  final bool isLoading;
  final Duration position;
  final Duration duration;
  final RepeatMode repeatMode;
  final bool shuffle;
  final String? error;
  /// True when the queue comes from a fixed playlist — suppresses auto-extension.
  final bool playlistMode;

  const PlayerState({
    this.currentSong,
    this.queue = const [],
    this.queueIndex = 0,
    this.isPlaying = false,
    this.isLoading = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.repeatMode = RepeatMode.none,
    this.shuffle = false,
    this.error,
    this.playlistMode = false,
  });

  PlayerState copyWith({
    Song? currentSong,
    List<Song>? queue,
    int? queueIndex,
    bool? isPlaying,
    bool? isLoading,
    Duration? position,
    Duration? duration,
    RepeatMode? repeatMode,
    bool? shuffle,
    String? error,
    bool clearError = false,
    bool? playlistMode,
  }) {
    return PlayerState(
      currentSong: currentSong ?? this.currentSong,
      queue: queue ?? this.queue,
      queueIndex: queueIndex ?? this.queueIndex,
      isPlaying: isPlaying ?? this.isPlaying,
      isLoading: isLoading ?? this.isLoading,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      repeatMode: repeatMode ?? this.repeatMode,
      shuffle: shuffle ?? this.shuffle,
      error: clearError ? null : (error ?? this.error),
      playlistMode: playlistMode ?? this.playlistMode,
    );
  }
}

/// Drives the native Android ExoPlayer (PlayerBridge / OffmusicPlayer)
/// via MethodChannel + EventChannel. The ExoPlayer is configured identically
/// to Kreate: OkHttpDataSource + ResolvingDataSource + NewPipeExtractor n-param.
class AudioPlayerService {
  static const _nativeMethod = MethodChannel('com.offmusic.offmusic/player');
  static const _events = EventChannel('com.offmusic.offmusic/player_events');

  /// True on platforms with no native player (Windows/Linux/macOS): playback
  /// is done in Dart by [DartPlayerBackend] instead of the native player.
  static final bool _useDartPlayer = !kIsWeb &&
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
  final DartPlayerBackend? _dart = _useDartPlayer ? DartPlayerBackend() : null;

  /// iOS: the native player can't stream YouTube links reliably (they are
  /// refused or cut off), so songs are downloaded first with the shared Dart
  /// downloader and the native player plays the local file, as on desktop.
  static final bool _isIOS = !kIsWeb && Platform.isIOS;

  /// Downloads [videoId] into [destPath]: in Dart on desktop and iOS, by the
  /// native layer on Android.
  Future<void> _downloadAudio(String videoId, String destPath) {
    if (_useDartPlayer || _isIOS) {
      return DartPlayerBackend.download(videoId, destPath);
    }
    return _method.invokeMethod('downloadAudio',
        {'videoId': videoId, 'destPath': destPath});
  }

  /// iOS: makes a cached file playable by AVPlayer (see
  /// DartPlayerBackend.prepareForAvPlayer) and stores its new path.
  /// macOS does this inside DartPlayerBackend.play; elsewhere a no-op.
  Future<String> _playableFile(String videoId, String path) async {
    if (!_isIOS) return path;
    final ready = await DartPlayerBackend.prepareForAvPlayer(path);
    if (ready != path) await _db.updateSongCache(videoId, ready);
    return ready;
  }
  /// Native method channel on Android/iOS; the Dart backend on desktop.
  late final PlayerChannel _method = PlayerChannel(_nativeMethod, _dart);

  final DatabaseService _db;
  final CacheService _cache;

  final _stateController = StreamController<PlayerState>.broadcast();
  final _songCachedController = StreamController<String>.broadcast();
  PlayerState _state = const PlayerState();
  StreamSubscription? _eventSub;
  Timer? _positionTimer;
  // Incremented each time a new song is requested. Stale loads check this
  // and bail out if superseded, preventing two songs playing at once.
  int _activeLoadId = 0;
  // Tracks in-flight background prefetch futures (videoId → Future<bool>).
  // Used to avoid starting a second concurrent download for the same song.
  final Map<String, Future<bool>> _activePrefetch = {};

  Stream<PlayerState> get stateStream => _stateController.stream;
  /// Emits a song ID each time a song is successfully cached to disk.
  Stream<String> get songCachedStream => _songCachedController.stream;
  PlayerState get state => _state;

  AudioPlayerService(this._db, this._cache) {
    _eventSub = (_dart?.events ?? _events.receiveBroadcastStream()).listen(
      _onNativeEvent,
      onError: (e) {
        debugPrint('[Audio] event channel error: $e');
        _updateState(_state.copyWith(error: e.toString(), isLoading: false));
      },
    );
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final map = Map<String, dynamic>.from(raw);

    // Commands routed from notification buttons (next/prev) and Android Auto
    final command = map['command'] as String?;
    if (command == 'skipNext') { AppLog.i('AudioService', 'native→skipNext'); unawaited(skipNext()); return; }
    if (command == 'skipPrev') { AppLog.i('AudioService', 'native→skipPrev'); unawaited(skipPrevious()); return; }
    if (command == 'songEnded') { AppLog.i('AudioService', 'native→songEnded | repeatMode=${_state.repeatMode}'); unawaited(_onSongEnded()); return; }
    if (command == 'streamCached') {
      // Native WebView download completed — persist the cache entry in the DB.
      final videoId = map['videoId'] as String?;
      final filePath = map['filePath'] as String?;
      if (videoId != null && filePath != null) {
        AppLog.i('AudioService', 'native→streamCached videoId=${videoId.substring(0, videoId.length.clamp(0, 11))} path=$filePath');
        unawaited(_db.updateSongCache(videoId, filePath));
        _songCachedController.add(videoId);
      }
      return;
    }
    if (command == 'autoQueue') {
      // Android Auto expanded a collection (quick picks / liked / playlist /
      // category) — sync Flutter's queue so the UI and skip logic are correct.
      final rawSongs = map['songs'] as List?;
      final startIndex = (map['startIndex'] as num?)?.toInt() ?? 0;
      if (rawSongs != null && rawSongs.isNotEmpty) {
        final queue = rawSongs
            .map((s) {
              final m = Map<String, dynamic>.from(s as Map);
              final id = m['id'] as String? ?? '';
              if (id.isEmpty) return null;
              return _db.getSong(id) ??
                  Song(
                    id: id,
                    title: m['title'] as String? ?? id,
                    artist: m['artist'] as String? ?? '',
                    artistId: '',
                    album: '',
                    albumId: '',
                    thumbnailUrl: m['thumbnailUrl'] as String? ?? '',
                    durationSeconds: 0,
                  );
            })
            .whereType<Song>()
            .toList();
        if (queue.isNotEmpty) {
          final idx = startIndex.clamp(0, queue.length - 1);
          _updateState(_state.copyWith(
            queue: queue,
            queueIndex: idx,
            currentSong: queue[idx],
            isLoading: true,
            clearError: true,
          ));
        }
      }
      return;
    }

    final error = map['error'] as String?;
    if (error != null) {
      AppLog.e('AudioService', 'native error: $error');
      _stopPositionTimer();

      // Error 3003 = unplayable file (bad container / partial download).
      // Delete the corrupt cached file and re-stream instead of skipping.
      if (error.contains('3003')) {
        final song = _state.currentSong;
        final badPath = song?.cachedAudioPath;
        if (song != null && badPath != null && badPath.isNotEmpty) {
          AppLog.w('AudioService', 'Corrupt cached file for ${song.id} — deleting and re-streaming');
          try { File(badPath).deleteSync(); } catch (_) {}
          _updateState(_state.copyWith(isLoading: true, clearError: true));
          unawaited(_loadAndPlay(song));
          return;
        }
      }

      // Auto-skip to the next song instead of halting.
      // This handles StreamResolver failures (YouTube API extraction errors,
      // network unavailable for non-cached songs) without requiring the user
      // to manually intervene. Music only stops when at the last/only song.
      final queue = _state.queue;
      final isLast = _state.queueIndex >= queue.length - 1;
      if (queue.length > 1 && !isLast) {
        AppLog.i('AudioService', 'native error → auto-skipping to next song (idx=${_state.queueIndex + 1}/${queue.length})');
        _updateState(_state.copyWith(isLoading: false, isPlaying: false, clearError: true));
        unawaited(skipNext());
      } else {
        _updateState(_state.copyWith(isLoading: false, isPlaying: false, error: error));
      }
      return;
    }

    final isPlaying = map['isPlaying'] as bool? ?? _state.isPlaying;
    // Log play↔pause transitions only (not every position tick)
    if (isPlaying != _state.isPlaying) {
      AppLog.i('AudioService', 'isPlaying changed: ${_state.isPlaying} → $isPlaying | song=${_state.currentSong?.id?.substring(0, 11) ?? "none"}');
    }
    final position = Duration(milliseconds: (map['position'] as num?)?.toInt() ?? 0);
    final duration = Duration(milliseconds: (map['duration'] as num?)?.toInt() ?? 0);

    // Sync Flutter's current song with what's actually playing natively.
    // This handles two cases:
    //   1. App reopened while music was playing in the background.
    //   2. Android Auto initiated playback of a song Flutter didn't request.
    final nativeVideoId = map['videoId'] as String?;
    final nativeDiffersFromCurrent = nativeVideoId != null &&
        nativeVideoId.isNotEmpty &&
        _state.currentSong?.id != nativeVideoId;

    // If we're actively loading a new song and native is still reporting the
    // OLD song (transition window), ignore the stale update entirely. This
    // prevents the old song's position from being shown after the user selects
    // a new song, and stops the old song's metadata from overwriting the new
    // song that Flutter already set in state.
    if (nativeDiffersFromCurrent && _state.isLoading) return;

    Song? restoredSong;
    if (nativeDiffersFromCurrent) {
      restoredSong = _db.getSong(nativeVideoId!);
      if (restoredSong == null) {
        // Build a minimal Song from the metadata in the event so the mini
        // player and now-playing screen can at least show title/artist.
        restoredSong = Song(
          id: nativeVideoId,
          title: map['title'] as String? ?? nativeVideoId,
          artist: map['artist'] as String? ?? '',
          artistId: '',
          album: '',
          albumId: '',
          thumbnailUrl: map['thumbnailUrl'] as String? ?? '',
          durationSeconds: duration.inSeconds,
        );
      }
      debugPrint('[Audio] synced current song from native: $nativeVideoId');
    }

    _updateState(_state.copyWith(
      currentSong: restoredSong ?? _state.currentSong,
      queue: restoredSong != null && _state.queue.isEmpty
          ? [restoredSong]
          : null,
      isPlaying: isPlaying,
      isLoading: map['isLoading'] as bool? ?? _state.isLoading,
      position: position,
      duration: duration,
      clearError: true,
    ));

    if (isPlaying && _positionTimer == null) {
      _startPositionTimer();
    } else if (!isPlaying) {
      _stopPositionTimer();
    }
  }

  void _startPositionTimer() {
    _positionTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!_state.isPlaying) {
        _stopPositionTimer();
        return;
      }
      final next = _state.position + const Duration(milliseconds: 500);
      if (next <= _state.duration) {
        _updateState(_state.copyWith(position: next));
      }
    });
  }

  void _stopPositionTimer() {
    _positionTimer?.cancel();
    _positionTimer = null;
  }

  void _updateState(PlayerState s) {
    _state = s;
    _stateController.add(s);
  }

  Future<void> playSong(Song song, {List<Song>? queue, int? index, bool playlistMode = false}) async {
    AppLog.i('AudioService', 'playSong | id=${song.id.substring(0, 11)} title="${song.title}" queueLen=${(queue ?? [song]).length} idx=${index ?? 0}');
    final newQueue = queue ?? [song];
    final newIndex = index ?? 0;

    _updateState(_state.copyWith(
      currentSong: song,
      queue: newQueue,
      queueIndex: newIndex,
      isLoading: true,
      clearError: true,
      playlistMode: playlistMode,
      position: Duration.zero,
      duration: Duration.zero,
    ));

    await _db.saveSong(song);
    await _db.incrementPlayCount(song.id);
    unawaited(_db.updateLastPlayed(song.id));
    await _loadAndPlay(song);
  }

  Future<void> _loadAndPlay(Song song) async {
    final id = ++_activeLoadId;
    try {
      debugPrint('[Audio] native play: ${song.id} (load#$id)');
      final cachedPath = await _cache.getCachedAudioPath(song.id);
      // If another song was requested while we were awaiting, bail out.
      if (id != _activeLoadId) {
        debugPrint('[Audio] load#$id superseded, aborting');
        return;
      }
      final meta = {
        'videoId': song.id,
        'title': song.title,
        'artist': song.artist,
        'thumbnailUrl': song.thumbnailUrl,
        'durationMs': song.durationSeconds * 1000,
      };
      if (cachedPath != null) {
        debugPrint('[Audio] playing from cache: $cachedPath');
        final path = await _playableFile(song.id, cachedPath);
        if (id != _activeLoadId) return;
        await _method.invokeMethod('play', {...meta, 'filePath': path});
      } else if (_useDartPlayer || _isIOS) {
        // If a background prefetch for this song is already running, wait for
        // it instead of starting a conflicting second yt-dlp process (both
        // would write to the same temp file, causing corruption / failure).
        final inFlight = _activePrefetch[song.id];
        String? preloadedPath;
        if (inFlight != null) {
          AppLog.i('AudioService', 'waiting for in-flight prefetch of ${song.id.substring(0, song.id.length.clamp(0, 11))}');
          await inFlight; // completes whether the prefetch succeeded or failed
          if (id != _activeLoadId) return;
          preloadedPath = await _cache.getCachedAudioPath(song.id);
          if (id != _activeLoadId) return;
        }

        if (preloadedPath != null) {
          debugPrint('[Audio] prefetch ready: $preloadedPath');
          final path = await _playableFile(song.id, preloadedPath);
          if (id != _activeLoadId) return;
          await _method.invokeMethod('play', {...meta, 'filePath': path});
        } else {
          // No prefetch was running (or it failed) — download now.
          final destPath = await _cache.getAudioFilePath(song.id);
          await _downloadAudio(song.id, destPath);
          await _db.updateSongCache(song.id, destPath);
          _songCachedController.add(song.id);
          if (id != _activeLoadId) return; // superseded while downloading
          final path = await _playableFile(song.id, destPath);
          if (id != _activeLoadId) return;
          await _method.invokeMethod('play', {...meta, 'filePath': path});
        }
      } else {
        await _method.invokeMethod('play', meta);
        // Only cache in background if this load is still the active one.
        if (id == _activeLoadId) _cacheInBackground(song);
      }
      // Prefetch the next song so it's ready when this one ends.
      if (id == _activeLoadId) _prefetchNext();
      // isLoading → false will come via event channel once buffering starts
    } catch (e) {
      debugPrint('[Audio] play error: $e');
      if (id == _activeLoadId) {
        _updateState(_state.copyWith(isLoading: false, error: e.toString()));
      }
    }
  }

  void _cacheInBackground(Song song) {
    cacheSong(song);
  }

  // Kick off a background download of the next queued song so it's ready
  // when the current song ends. No-ops if already cached, already prefetching,
  // in shuffle mode (next song is unpredictable), or at end of queue.
  void _prefetchNext() {
    final queue = _state.queue;
    if (queue.isEmpty || _state.shuffle) return;
    if (_state.repeatMode == RepeatMode.one) return;

    int nextIndex = _state.queueIndex + 1;
    if (nextIndex >= queue.length) {
      if (_state.repeatMode == RepeatMode.all) {
        nextIndex = 0;
      } else {
        return;
      }
    }

    final next = queue[nextIndex];
    if (next.isAvailableOffline) return;
    if (_activePrefetch.containsKey(next.id)) return; // already in-flight

    AppLog.i('AudioService', 'prefetch next: ${next.id.substring(0, next.id.length.clamp(0, 11))} "${next.title}"');
    final f = cacheSong(next);
    _activePrefetch[next.id] = f;
    f.whenComplete(() => _activePrefetch.remove(next.id));
  }

  /// Downloads [song] to local storage without playing it.
  /// Returns true on success, false on failure.
  Future<bool> cacheSong(Song song) async {
    if (song.isAvailableOffline) return true;
    try {
      final destPath = await _cache.getAudioFilePath(song.id);
      String? actualPath;
      if (_useDartPlayer || _isIOS) {
        await _downloadAudio(song.id, destPath);
      } else {
        // Native returns the actual path used (extension matches stream container).
        actualPath = await _method.invokeMethod<String>('downloadAudio',
            {'videoId': song.id, 'destPath': destPath});
      }
      await _db.updateSongCache(song.id, actualPath ?? destPath);
      _songCachedController.add(song.id);
      debugPrint('[Audio] cached: ${song.id}');
      return true;
    } catch (e) {
      debugPrint('[Audio] cache failed for ${song.id}: $e');
      return false;
    }
  }

  Future<void> togglePlay() async {
    final action = _state.isPlaying ? 'pause' : 'resume';
    AppLog.i('AudioService', 'togglePlay → $action | song=${_state.currentSong?.id?.substring(0, 11) ?? "none"}');
    try {
      if (_state.isPlaying) {
        await _method.invokeMethod('pause');
      } else {
        await _method.invokeMethod('resume');
      }
    } catch (e) {
      AppLog.e('AudioService', 'togglePlay error: $e');
    }
  }

  Future<void> seek(Duration position) async {
    try {
      await _method.invokeMethod('seek', {'positionMs': position.inMilliseconds});
    } catch (e) {
      debugPrint('[Audio] seek error: $e');
    }
  }

  Future<void> skipNext() async {
    final queue = _state.queue;
    if (queue.isEmpty) return;
    int nextIndex = _state.shuffle
        ? (DateTime.now().millisecondsSinceEpoch % queue.length)
        : (_state.queueIndex + 1) % queue.length;
    final next = queue[nextIndex];
    _updateState(_state.copyWith(queueIndex: nextIndex, currentSong: next, position: Duration.zero, duration: Duration.zero));
    await _loadAndPlay(next);
  }

  Future<void> skipPrevious() async {
    if (_state.position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }
    final queue = _state.queue;
    if (queue.isEmpty) return;
    int prevIndex = (_state.queueIndex - 1 + queue.length) % queue.length;
    final prev = queue[prevIndex];
    _updateState(_state.copyWith(queueIndex: prevIndex, currentSong: prev, position: Duration.zero, duration: Duration.zero));
    await _loadAndPlay(prev);
  }

  /// Called when a song finishes playing naturally. Respects repeat mode:
  /// - RepeatMode.one  → seek to start and resume
  /// - RepeatMode.all  → advance to next (wraps around)
  /// - RepeatMode.none → advance only if not at the end of the queue
  Future<void> _onSongEnded() async {
    switch (_state.repeatMode) {
      case RepeatMode.one:
        await seek(Duration.zero);
        try { await _method.invokeMethod('resume'); } catch (_) {}
      case RepeatMode.all:
        await skipNext();
      case RepeatMode.none:
        final queue = _state.queue;
        if (queue.isEmpty) return;
        final isLast = _state.queueIndex >= queue.length - 1;
        if (!isLast) await skipNext();
    }
  }

  void cycleRepeat() {
    final next = RepeatMode.values[
        (_state.repeatMode.index + 1) % RepeatMode.values.length];
    _updateState(_state.copyWith(repeatMode: next));
  }

  void toggleShuffle() => _updateState(_state.copyWith(shuffle: !_state.shuffle));

  Future<void> addToQueue(Song song) async {
    final queue = List<Song>.from(_state.queue)..add(song);
    _updateState(_state.copyWith(queue: queue));
    await _db.saveSong(song);
  }

  /// Replaces the queue in-place without changing the current song or position.
  void updateQueue(List<Song> newQueue) {
    _updateState(_state.copyWith(queue: newQueue));
  }

  // ── Android Auto data push ─────────────────────────────────────────────

  Future<void> setAutoQuickPicks(List<Song> songs) async {
    try {
      await _method.invokeMethod('auto_setQuickPicks', {
        'songs': songs.take(50).map(_songToAutoMap).toList(),
      });
    } catch (_) {}
  }

  Future<void> setAutoLikedSongs(List<Song> songs) async {
    try {
      await _method.invokeMethod('auto_setLikedSongs', {
        'songs': songs.take(50).map(_songToAutoMap).toList(),
      });
    } catch (_) {}
  }

  Future<void> setAutoPlaylists(List<Map<String, dynamic>> playlists) async {
    try {
      await _method.invokeMethod('auto_setPlaylists', {
        'playlists': playlists.take(20).toList(),
      });
    } catch (_) {}
  }

  /// Send synced lyrics (with timestamps) to Android Auto for subtitle display.
  /// For unsynced lyrics or when clearing, pass an empty list.
  Future<void> setAutoLyrics(List<LyricLine> lines) async {
    try {
      await _method.invokeMethod('auto_setLyrics', {
        'lines': lines.map((l) => {
          'ms': l.timestamp.inMilliseconds,
          'text': l.text,
        }).toList(),
      });
    } catch (_) {}
  }

  Future<void> setAutoCategories(List<Map<String, dynamic>> categories) async {
    try {
      await _method.invokeMethod('auto_setCategories', {
        'categories': categories.take(6).toList(),
      });
    } catch (_) {}
  }

  Future<void> setAutoAutoplay(bool enabled) async {
    try {
      await _method.invokeMethod('auto_setAutoplay', {'enabled': enabled});
    } catch (_) {}
  }

  Future<void> clearYouTubeSession() async {
    try {
      await _method.invokeMethod('clearSession');
    } catch (_) {}
  }

  static Map<String, String?> _songToAutoMap(Song song) => {
    'id': song.id,
    'title': song.title,
    'artist': song.artist,
    'thumbnailUrl': song.thumbnailUrl,
    'cachedAudioPath': song.cachedAudioPath,
  };

  Future<void> dispose() async {
    _stopPositionTimer();
    await _eventSub?.cancel();
    await _dart?.dispose();
    await _stateController.close();
    await _songCachedController.close();
  }
}
