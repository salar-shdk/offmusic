import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../models/song.dart';
import '../services/audio_service.dart';
import '../services/database_service.dart';
import '../services/home_service.dart';
import '../services/youtube_service.dart';

class HomeProvider extends ChangeNotifier {
  final HomeService _homeService;
  final DatabaseService _db;
  final AudioPlayerService _audioService;
  final YouTubeService _yt;

  List<Song> _recommendedSongs = [];
  bool _recommendedLoading = false;
  bool _filling = false;
  String? _lastFilledSongId;

  // Track songs played since last Quick Picks refresh.
  int _playsSinceRefresh = 0;
  String? _lastSeenSongId;
  static const _kRefreshEvery = 5; // refresh Quick Picks every 5 songs played
  static const _kQuickPicksTarget = 24;
  static const _kMaxPerArtist = 3; // max songs per artist for variety

  HomeProvider(this._homeService, this._db, this._audioService, this._yt) {
    _loadRecommended();
    _audioService.stateStream.listen(_onPlayerState);
  }

  List<Song> get recommendedSongs => _recommendedSongs;
  bool get recommendedLoading => _recommendedLoading;

  // ── Recommendations ───────────────────────────────────────────────────────

  Future<void> _loadRecommended() async {
    _recommendedLoading = true;
    notifyListeners();

    final picks = await _buildQuickPicks();
    _recommendedSongs = picks;
    _recommendedLoading = false;
    notifyListeners();
    unawaited(_audioService.setAutoQuickPicks(_recommendedSongs));
    unawaited(_loadAutoCategories());
  }

  /// Builds exactly [_kQuickPicksTarget] Quick Picks using YouTube's Auto Mix.
  ///
  /// Seeds come from the user's listening history (recently played → most
  /// played → liked songs). For each seed, the YouTube Music RDAMVM radio
  /// endpoint returns ~25 genuinely similar songs — the same engine as YTM's
  /// "Start Radio" feature. Songs are pooled, deduplicated, capped at
  /// [_kMaxPerArtist] per artist for variety, and shuffled.
  ///
  /// Falls back to category search when listening history is absent or the
  /// recommendation pool is too small.
  Future<List<Song>> _buildQuickPicks() async {
    final rng = Random();
    final seeds = _buildSeeds();

    if (seeds.isEmpty) return _categoryFallbackPicks(rng);

    final seen = <String>{};
    final artistCount = <String, int>{};
    final pool = <Song>[];

    // Process seeds in batches of 3 (avoid hammering the API in parallel).
    for (int i = 0; i < seeds.length; i += 3) {
      if (pool.length >= _kQuickPicksTarget * 2) break;
      final batch = seeds.skip(i).take(3).toList();
      final results = await Future.wait(
        batch.map((seed) => _homeService.getAutoMix(seed.id)),
      );
      for (final songs in results) {
        for (final song in songs) {
          if (!seen.add(song.id)) continue;
          final count = artistCount[song.artist] ?? 0;
          if (count >= _kMaxPerArtist) continue;
          pool.add(song);
          artistCount[song.artist] = count + 1;
        }
      }
    }

    // Top up with category songs when recommendations aren't enough.
    if (pool.length < _kQuickPicksTarget) {
      final extra = await _categoryFallbackPicks(rng);
      for (final s in extra) {
        if (seen.add(s.id)) pool.add(s);
        if (pool.length >= _kQuickPicksTarget) break;
      }
    }

    pool.shuffle(rng);
    return pool.take(_kQuickPicksTarget).toList();
  }

  /// Builds an ordered seed list from listening history.
  ///
  /// Priority:
  ///   0. Currently playing song (strongest real-time signal)
  ///   1. Recency+playcount scored seeds (recent favourites with time decay)
  ///   2. Discovery seed — a liked song not in recent history (avoids echo chamber)
  List<Song> _buildSeeds() {
    final seen = <String>{};
    final seeds = <Song>[];

    // 0. Currently playing — highest-relevance seed for in-session picks.
    final nowSong = _audioService.state.currentSong;
    if (nowSong != null && seen.add(nowSong.id)) seeds.add(nowSong);

    // 1. Combined recency × play-count scored seeds (up to 8).
    for (final id in _db.getScoredSeedIds(limit: 12)) {
      final song = _db.getSong(id);
      if (song != null && seen.add(song.id)) seeds.add(song);
      if (seeds.length >= 9) break;
    }

    // 2. Discovery seed: a liked song not already in the seed list.
    // Shuffled so each refresh surfaces a different discovery seed.
    final liked = List<Song>.from(_db.getLikedSongs())..shuffle();
    for (final song in liked) {
      if (seen.add(song.id)) { seeds.add(song); break; }
    }

    return seeds;
  }

  /// Full category fallback: fetches all auto-categories and returns a
  /// shuffled sample of [_kQuickPicksTarget] songs.
  Future<List<Song>> _categoryFallbackPicks(Random rng) async {
    final seen = <String>{};
    final all = <Song>[];
    await Future.wait(_kAutoCategories.map((cat) async {
      try {
        final result = await _homeService.getCategorySongs(
            cat.$1.replaceAll('_', ' '));
        for (final s in result.songs) {
          if (seen.add(s.id)) all.add(s);
        }
      } catch (_) {}
    }));
    all.shuffle(rng);
    return all.take(_kQuickPicksTarget).toList();
  }

  static const _kAutoCategories = [
    ('pop_hits',       'Pop Hits'),
    ('hip_hop',        'Hip-Hop'),
    ('rock_classics',  'Rock'),
    ('electronic',     'Electronic'),
    ('rnb_soul',       'R&B / Soul'),
  ];

  Future<void> _loadAutoCategories() async {
    final results = await Future.wait(
      _kAutoCategories.map((cat) async {
        try {
          final result = await _homeService.getCategorySongs(cat.$1.replaceAll('_', ' '));
          if (result.songs.isNotEmpty) {
            return <String, dynamic>{
              'id': cat.$1,
              'name': cat.$2,
              'songs': result.songs.take(20).map((s) => {
                'id': s.id,
                'title': s.title,
                'artist': s.artist,
                'thumbnailUrl': s.thumbnailUrl,
              }).toList(),
            };
          }
        } catch (_) {}
        return null;
      }),
    );
    final categories = results.whereType<Map<String, dynamic>>().toList();
    if (categories.isNotEmpty) {
      unawaited(_audioService.setAutoCategories(categories));
    }
  }

  // ── Quick Picks: explicit radio start ─────────────────────────────────────

  /// Plays [song] immediately with an instant queue from recommended songs,
  /// then enriches the queue with actual related songs in the background.
  Future<void> startRadio(Song song) async {
    _lastFilledSongId = song.id;

    // Build an immediate queue from already-loaded recommended songs so the
    // user always sees a full queue without waiting for any network call.
    final siblings = (_recommendedSongs.where((s) => s.id != song.id).toList()
      ..shuffle());
    final initialQueue = [song, ...siblings];

    await _audioService.playSong(
      song,
      queue: initialQueue.length > 1 ? initialQueue : null,
      playlistMode: false,
    );
    debugPrint('[Home] startRadio: immediate queue of ${initialQueue.length} songs');

    // Enrich with actual related songs in background.
    final related = await _fetchRelated(song);
    if (related.isEmpty) return;

    final current = _audioService.state.currentSong;
    if (current?.id != song.id) return; // user switched song
    if (_audioService.state.playlistMode) return;

    _audioService.updateQueue([song, ...related.where((s) => s.id != song.id)]);
    debugPrint('[Home] startRadio: enriched queue with ${related.length} related songs');
  }

  // ── Auto-fill for songs played from search / library ─────────────────────

  void _onPlayerState(PlayerState state) {
    if (state.currentSong == null) return;
    final songId = state.currentSong!.id;

    // Count unique song changes to know when to refresh Quick Picks.
    if (songId != _lastSeenSongId) {
      _lastSeenSongId = songId;
      _playsSinceRefresh++;
      if (_playsSinceRefresh >= _kRefreshEvery && !_recommendedLoading) {
        _playsSinceRefresh = 0;
        unawaited(_refreshQuickPicksQuietly());
      }
    }

    if (state.playlistMode) return;

    final queueLen = state.queue.length;
    final idx = state.queueIndex;

    // Fill when queue has only 1 song and we haven't already filled for it.
    if (queueLen <= 1 && songId != _lastFilledSongId && !_filling) {
      _doFill(state.currentSong!);
      return;
    }

    // Auto-extend when within 2 songs of the end.
    if (!_filling && queueLen > 1 && idx >= queueLen - 2) {
      _extendQueue(state.currentSong!);
    }
  }

  /// Silently rebuilds Quick Picks in the background after songs are played.
  /// Does not show a loading indicator — updates when ready.
  Future<void> _refreshQuickPicksQuietly() async {
    final picks = await _buildQuickPicks();
    if (picks.isNotEmpty) {
      _recommendedSongs = picks;
      notifyListeners();
      unawaited(_audioService.setAutoQuickPicks(_recommendedSongs));
    }
  }

  Future<void> _doFill(Song seed) async {
    if (_filling) return;
    _filling = true;
    try {
      final songs = await _fetchRelated(seed);
      if (songs.isEmpty) return; // don't mark as filled — allow retry later

      final current = _audioService.state.currentSong;
      if (current == null || current.id != seed.id) return; // song changed
      if (_audioService.state.playlistMode) return;

      final newQueue = [current, ...songs.where((s) => s.id != current.id)];
      _audioService.updateQueue(newQueue);
      _lastFilledSongId = seed.id; // mark ONLY on success
      debugPrint('[Home] filled queue: ${newQueue.length} songs for ${seed.id}');
    } catch (e) {
      debugPrint('[Home] fill error: $e');
    } finally {
      _filling = false;
    }
  }

  Future<void> _extendQueue(Song seed) async {
    if (_filling) return;
    _filling = true;
    try {
      var songs = await _fetchRelated(seed);

      // Fallback to recommended songs if related fetch returned nothing.
      if (songs.isEmpty && _recommendedSongs.isNotEmpty) {
        songs = _recommendedSongs.where((s) => s.id != seed.id).toList()
          ..shuffle();
      }

      if (songs.isEmpty) return;
      if (_audioService.state.playlistMode) return;

      final existing = _audioService.state.queue;
      final existingIds = existing.map((s) => s.id).toSet();
      final toAdd =
          songs.where((s) => !existingIds.contains(s.id)).take(10).toList();
      if (toAdd.isEmpty) return;

      _audioService.updateQueue([...existing, ...toAdd]);
      debugPrint('[Home] extended queue by ${toAdd.length}');
    } catch (e) {
      debugPrint('[Home] extend error: $e');
    } finally {
      _filling = false;
    }
  }

  /// Fetches songs similar to [seed] for queue filling.
  /// Primary: RDAMVM Auto Mix (YouTube's radio algorithm).
  /// Secondary: "next" related endpoint.
  /// Fallback: cached songs.
  Future<List<Song>> _fetchRelated(Song seed) async {
    try {
      final songs = await _homeService.getAutoMix(seed.id);
      if (songs.isNotEmpty) return songs;
    } catch (_) {}

    try {
      final songs = await _homeService.getRelatedSongs(seed.id);
      if (songs.isNotEmpty) return songs;
    } catch (_) {}

    debugPrint('[Home] offline fallback queue for ${seed.id}');
    return _db.getCachedSongs()
        .where((s) => s.id != seed.id)
        .toList()
      ..shuffle();
  }

  // ── Category playback ─────────────────────────────────────────────────────

  Future<void> playCategory(String query) async {
    final result = await _homeService.getCategorySongs(query);
    if (result.songs.isNotEmpty) {
      await _audioService.playSong(result.songs.first,
          queue: result.songs, playlistMode: false);
    }
  }

  Future<void> refresh() => _loadRecommended();

  @override
  void dispose() {
    _homeService.dispose();
    super.dispose();
  }
}
