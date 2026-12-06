import 'dart:io';
import 'dart:math' as math;
import 'package:hive_flutter/hive_flutter.dart';
import 'package:uuid/uuid.dart';
import '../models/song.dart';
import '../models/album.dart';
import '../models/artist.dart';
import '../models/playlist.dart';
import 'app_paths.dart';

class DatabaseService {
  static const _songsBox = 'songs';
  static const _albumsBox = 'albums';
  static const _artistsBox = 'artists';
  static const _playlistsBox = 'playlists';

  static const _playCountsBox = 'play_counts';
  static const _lastPlayedBox = 'last_played';
  static const _metaBox = 'meta';
  static const _playlistOrderKey = 'playlist_order';

  static Future<void> init() async {
    await AppPaths.init();
    if (Platform.isLinux) {
      Hive.init(AppPaths.dataDir.path);
    } else {
      await Hive.initFlutter();
    }
    Hive.registerAdapter(SongAdapter());
    Hive.registerAdapter(AlbumAdapter());
    Hive.registerAdapter(ArtistAdapter());
    Hive.registerAdapter(PlaylistAdapter());
    await Future.wait([
      Hive.openBox<Song>(_songsBox),
      Hive.openBox<Album>(_albumsBox),
      Hive.openBox<Artist>(_artistsBox),
      Hive.openBox<Playlist>(_playlistsBox),
      Hive.openBox<int>(_playCountsBox),
      Hive.openBox<int>(_lastPlayedBox),
      Hive.openBox<dynamic>(_metaBox),
    ]);

    final oldDir = AppPaths.migratedFrom;
    if (oldDir != null) {
      for (final song in Hive.box<Song>(_songsBox).values) {
        final path = song.cachedAudioPath;
        if (path != null && path.startsWith('$oldDir/')) {
          song.cachedAudioPath =
              AppPaths.dataDir.path + path.substring(oldDir.length);
          await song.save();
        }
      }
    }
  }

  // Songs
  Box<Song> get _songs => Hive.box<Song>(_songsBox);

  Song? getSong(String id) => _songs.get(id);

  List<Song> getAllSongs() => _songs.values.toList();

  List<Song> getLikedSongs() =>
      _songs.values.where((s) => s.isLiked).toList();

  List<Song> getCachedSongs() => _songs.values
      .where((s) => s.isAvailableOffline)
      .toList()
    ..sort((a, b) => (b.cachedAt ?? DateTime(0)).compareTo(a.cachedAt ?? DateTime(0)));

  Future<void> saveSong(Song song) async {
    // If the incoming song has richer data (duration, play count) than the
    // stored record, merge it in so the extra info is visible everywhere.
    final existing = _songs.get(song.id);
    if (existing != null) {
      if (song.durationSeconds > 0 && existing.durationSeconds == 0) {
        existing.durationSeconds = song.durationSeconds;
      }
      if (song.playCount != null && existing.playCount == null) {
        existing.playCount = song.playCount;
      }
      await existing.save();
      // Also persist the full incoming record to pick up any other field changes.
    }
    await _songs.put(song.id, song);
  }

  Future<void> toggleSongLike(String id) async {
    final song = _songs.get(id);
    if (song != null) {
      song.isLiked = !song.isLiked;
      await song.save();
    }
  }

  // Last played timestamps (epoch ms)
  Box<int> get _lastPlayed => Hive.box<int>(_lastPlayedBox);

  Future<void> updateLastPlayed(String songId) =>
      _lastPlayed.put(songId, DateTime.now().millisecondsSinceEpoch);

  /// Deletes cached audio for songs not played in the last [days] days,
  /// skipping songs that belong to any playlist.
  /// Returns the number of songs cleaned up.
  Future<int> deleteUnplayedSongs(int days) async {
    final cutoff = DateTime.now()
        .subtract(Duration(days: days))
        .millisecondsSinceEpoch;
    // Build set of song IDs that are in any playlist.
    final playlistSongIds = _playlists.values
        .expand((pl) => pl.songIds)
        .toSet();
    int count = 0;
    for (final song in _songs.values.where((s) => s.isAvailableOffline)) {
      if (playlistSongIds.contains(song.id)) continue; // keep playlist songs
      final lastMs = _lastPlayed.get(song.id);
      // Never played OR played before cutoff
      if (lastMs == null || lastMs < cutoff) {
        final path = song.cachedAudioPath;
        song.cachedAudioPath = null;
        song.cachedAt = null;
        await song.save();
        if (path != null) {
          try {
            final f = File(path);
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
        count++;
      }
    }
    return count;
  }

  // Play counts
  Box<int> get _playCounts => Hive.box<int>(_playCountsBox);

  Future<void> incrementPlayCount(String songId) async {
    final current = _playCounts.get(songId) ?? 0;
    await _playCounts.put(songId, current + 1);
  }

  /// Returns song IDs sorted by play count descending.
  List<String> getMostPlayedSongIds({int limit = 5}) {
    final entries = _playCounts.keys
        .map((k) => MapEntry(k as String, _playCounts.get(k) ?? 0))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(limit).map((e) => e.key).toList();
  }

  /// Returns song IDs sorted by most recently played.
  List<String> getRecentlyPlayedSongIds({int limit = 5}) {
    final entries = _lastPlayed.keys
        .map((k) => MapEntry(k as String, _lastPlayed.get(k) ?? 0))
        .toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(limit).map((e) => e.key).toList();
  }

  /// Returns epoch-ms timestamp of when [songId] was last played, or null.
  int? getLastPlayedMs(String songId) => _lastPlayed.get(songId);

  /// Returns songs scored by a combined recency+playcount signal, highest first.
  ///
  /// Score = playCount × exp(−daysSinceLastPlay / 30), which weights recent
  /// plays heavily while still surfacing all-time favourites. Songs never played
  /// are excluded. The [nowMs] parameter defaults to the current time and is
  /// exposed for testing.
  List<String> getScoredSeedIds({int limit = 10, int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final msPerDay = 86400000.0;
    final entries = _lastPlayed.keys.map((k) {
      final id = k as String;
      final lastMs = _lastPlayed.get(id) ?? 0;
      final playCount = (_playCounts.get(id) ?? 1).toDouble();
      final daysSince = (now - lastMs) / msPerDay;
      final score = playCount * math.exp(-daysSince / 30.0);
      return MapEntry(id, score);
    }).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(limit).map((e) => e.key).toList();
  }

  Future<void> updateSongCache(String id, String? path) async {
    final song = _songs.get(id);
    if (song != null) {
      song.cachedAudioPath = path?.isNotEmpty == true ? path : null;
      song.cachedAt = song.cachedAudioPath != null ? DateTime.now() : null;
      await song.save();
    }
  }

  // Albums
  Box<Album> get _albums => Hive.box<Album>(_albumsBox);

  Album? getAlbum(String id) => _albums.get(id);

  List<Album> getLikedAlbums() =>
      _albums.values.where((a) => a.isLiked).toList();

  Future<void> saveAlbum(Album album) => _albums.put(album.id, album);

  Future<void> toggleAlbumLike(String id) async {
    final album = _albums.get(id);
    if (album != null) {
      album.isLiked = !album.isLiked;
      await album.save();
    }
  }

  // Artists
  Box<Artist> get _artists => Hive.box<Artist>(_artistsBox);

  Artist? getArtist(String id) => _artists.get(id);

  List<Artist> getLikedArtists() =>
      _artists.values.where((a) => a.isLiked).toList();

  Future<void> saveArtist(Artist artist) => _artists.put(artist.id, artist);

  Future<void> toggleArtistLike(String id) async {
    final artist = _artists.get(id);
    if (artist != null) {
      artist.isLiked = !artist.isLiked;
      await artist.save();
    }
  }

  // Playlists
  Box<Playlist> get _playlists => Hive.box<Playlist>(_playlistsBox);
  Box<dynamic> get _meta => Hive.box<dynamic>(_metaBox);

  List<Playlist> getAllPlaylists() {
    final all = _playlists.values.toList();
    final order = (_meta.get(_playlistOrderKey) as List?)?.cast<String>();
    if (order == null || order.isEmpty) return all;
    // Sort by saved order; playlists not in the order list go to the end.
    final indexed = {for (var i = 0; i < order.length; i++) order[i]: i};
    all.sort((a, b) {
      final ia = indexed[a.id] ?? order.length;
      final ib = indexed[b.id] ?? order.length;
      return ia.compareTo(ib);
    });
    return all;
  }

  Future<void> savePlaylistOrder(List<String> orderedIds) =>
      _meta.put(_playlistOrderKey, orderedIds);

  Playlist? getPlaylist(String id) => _playlists.get(id);

  Future<void> savePlaylist(Playlist playlist) =>
      _playlists.put(playlist.id, playlist);

  Future<void> deletePlaylist(String id) => _playlists.delete(id);

  Future<void> addSongToPlaylist(String playlistId, String songId) async {
    final pl = _playlists.get(playlistId);
    if (pl != null && !pl.songIds.contains(songId)) {
      pl.songIds.add(songId);
      await pl.save();
    }
  }

  Future<void> removeSongFromPlaylist(String playlistId, String songId) async {
    final pl = _playlists.get(playlistId);
    if (pl != null) {
      pl.songIds.remove(songId);
      await pl.save();
    }
  }

  Future<void> reorderSongsInPlaylist(
      String playlistId, List<String> newOrder) async {
    final pl = _playlists.get(playlistId);
    if (pl != null) {
      pl.songIds
        ..clear()
        ..addAll(newOrder);
      await pl.save();
    }
  }

  // ── Import / Export ──────────────────────────────────────────────────────

  Map<String, dynamic> exportData() {
    return {
      'version': 1,
      'exportedAt': DateTime.now().toIso8601String(),
      'likedSongs': getLikedSongs().map((s) => {
            'id': s.id,
            'title': s.title,
            'artist': s.artist,
            'artistId': s.artistId,
            'album': s.album,
            'albumId': s.albumId,
            'thumbnailUrl': s.thumbnailUrl,
            'durationSeconds': s.durationSeconds,
          }).toList(),
      'likedAlbums': getLikedAlbums().map((a) => {
            'id': a.id,
            'title': a.title,
            'artist': a.artist,
            'artistId': a.artistId,
            'thumbnailUrl': a.thumbnailUrl,
            'year': a.year,
            'songIds': a.songIds,
          }).toList(),
      'likedArtists': getLikedArtists().map((a) => {
            'id': a.id,
            'name': a.name,
            'thumbnailUrl': a.thumbnailUrl,
            'description': a.description,
          }).toList(),
      'playlists': getAllPlaylists().map((pl) => {
            'id': pl.id,
            'name': pl.name,
            'description': pl.description,
            'createdAt': pl.createdAt.toIso8601String(),
            'songIds': pl.songIds,
            'songs': pl.songIds
                .map(getSong)
                .whereType<Song>()
                .map((s) => {
                      'id': s.id,
                      'title': s.title,
                      'artist': s.artist,
                      'artistId': s.artistId,
                      'album': s.album,
                      'albumId': s.albumId,
                      'thumbnailUrl': s.thumbnailUrl,
                      'durationSeconds': s.durationSeconds,
                    })
                .toList(),
          }).toList(),
    };
  }

  Future<void> importData(Map<String, dynamic> data) async {
    Song songFromMap(Map<String, dynamic> m, {bool isLiked = false}) => Song(
          id: m['id'] as String,
          title: m['title'] as String,
          artist: m['artist'] as String,
          artistId: m['artistId'] as String,
          album: m['album'] as String,
          albumId: m['albumId'] as String,
          thumbnailUrl: m['thumbnailUrl'] as String,
          durationSeconds: m['durationSeconds'] as int,
          isLiked: isLiked,
        );

    for (final raw in (data['likedSongs'] as List? ?? [])) {
      final m = raw as Map<String, dynamic>;
      final existing = getSong(m['id'] as String);
      if (existing == null) {
        await saveSong(songFromMap(m, isLiked: true));
      } else if (!existing.isLiked) {
        existing.isLiked = true;
        await existing.save();
      }
    }

    for (final raw in (data['likedAlbums'] as List? ?? [])) {
      final m = raw as Map<String, dynamic>;
      final id = m['id'] as String;
      final existing = getAlbum(id);
      if (existing == null) {
        await saveAlbum(Album(
          id: id,
          title: m['title'] as String,
          artist: m['artist'] as String,
          artistId: m['artistId'] as String,
          thumbnailUrl: m['thumbnailUrl'] as String,
          year: m['year'] as int,
          songIds: List<String>.from(m['songIds'] as List),
          isLiked: true,
        ));
      } else if (!existing.isLiked) {
        existing.isLiked = true;
        await existing.save();
      }
    }

    for (final raw in (data['likedArtists'] as List? ?? [])) {
      final m = raw as Map<String, dynamic>;
      final id = m['id'] as String;
      final existing = getArtist(id);
      if (existing == null) {
        await saveArtist(Artist(
          id: id,
          name: m['name'] as String,
          thumbnailUrl: m['thumbnailUrl'] as String,
          description: m['description'] as String?,
          isLiked: true,
        ));
      } else if (!existing.isLiked) {
        existing.isLiked = true;
        await existing.save();
      }
    }

    for (final raw in (data['playlists'] as List? ?? [])) {
      final m = raw as Map<String, dynamic>;
      final id = m['id'] as String;
      // Save any songs embedded in the playlist that don't exist yet.
      for (final songRaw in (m['songs'] as List? ?? [])) {
        final sm = songRaw as Map<String, dynamic>;
        if (getSong(sm['id'] as String) == null) {
          await saveSong(songFromMap(sm));
        }
      }
      if (getPlaylist(id) == null) {
        await savePlaylist(Playlist(
          id: id,
          name: m['name'] as String,
          description: m['description'] as String?,
          songIds: List<String>.from(m['songIds'] as List),
          createdAt: DateTime.parse(m['createdAt'] as String),
        ));
      }
    }
  }

  /// Serialises a single playlist (and its songs) to a shareable map.
  /// Uses the same structure as [exportData] but scoped to one playlist,
  /// so [importPlaylist] (and the existing importData) can handle it.
  Map<String, dynamic> exportPlaylist(String playlistId) {
    final pl = getPlaylist(playlistId);
    if (pl == null) return {};
    return {
      'version': 1,
      'type': 'playlist',
      'exportedAt': DateTime.now().toIso8601String(),
      'playlist': {
        'id': pl.id,
        'name': pl.name,
        'description': pl.description,
        'createdAt': pl.createdAt.toIso8601String(),
        'songIds': pl.songIds,
        'songs': pl.songIds
            .map(getSong)
            .whereType<Song>()
            .map((s) => {
                  'id': s.id,
                  'title': s.title,
                  'artist': s.artist,
                  'artistId': s.artistId,
                  'album': s.album,
                  'albumId': s.albumId,
                  'thumbnailUrl': s.thumbnailUrl,
                  'durationSeconds': s.durationSeconds,
                })
            .toList(),
      },
    };
  }

  /// Imports a single playlist exported by [exportPlaylist].
  /// Always assigns a fresh UUID so the imported copy never collides with
  /// an existing playlist (two users sharing the same file both get their
  /// own independent copy).
  Future<void> importPlaylist(Map<String, dynamic> data) async {
    final m = data['playlist'] as Map<String, dynamic>?;
    if (m == null) return;

    // Save any songs not already in the DB
    for (final songRaw in (m['songs'] as List? ?? [])) {
      final sm = songRaw as Map<String, dynamic>;
      if (getSong(sm['id'] as String) == null) {
        await saveSong(Song(
          id: sm['id'] as String,
          title: sm['title'] as String,
          artist: sm['artist'] as String,
          artistId: sm['artistId'] as String,
          album: sm['album'] as String,
          albumId: sm['albumId'] as String,
          thumbnailUrl: sm['thumbnailUrl'] as String,
          durationSeconds: sm['durationSeconds'] as int,
        ));
      }
    }

    // Always create with a new ID so sharing never silently no-ops
    await savePlaylist(Playlist(
      id: const Uuid().v4(),
      name: m['name'] as String,
      description: m['description'] as String?,
      songIds: List<String>.from(m['songIds'] as List),
      createdAt: DateTime.now(),
    ));
  }
}
