import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:provider/provider.dart';
import '../models/album.dart';
import '../models/song.dart';
import '../providers/player_provider.dart';
import '../providers/library_provider.dart';
import '../services/database_service.dart';
import '../services/youtube_service.dart';
import '../widgets/song_tile.dart';

class AlbumScreen extends StatefulWidget {
  final Album album;

  const AlbumScreen({super.key, required this.album});

  @override
  State<AlbumScreen> createState() => _AlbumScreenState();
}

class _AlbumScreenState extends State<AlbumScreen> {
  List<Song> _songs = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadSongs();
  }

  Future<void> _loadSongs() async {
    final yt = context.read<YouTubeService>();
    final db = context.read<DatabaseService>();
    final (songs, _) = await yt.getAlbumSongs(widget.album.id,
        fallbackThumb: widget.album.thumbnailUrl);
    // Merge cached playCount / durationSeconds from DB for richer display.
    final enriched = songs.map((s) {
      final stored = db.getSong(s.id);
      if (stored == null) return s;
      if (stored.playCount != null && s.playCount == null) {
        s.playCount = stored.playCount;
      }
      if (stored.durationSeconds > 0 && s.durationSeconds == 0) {
        s.durationSeconds = stored.durationSeconds;
      }
      return s;
    }).toList();
    if (mounted) {
      setState(() {
        _songs = enriched;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = context.watch<LibraryProvider>();
    final album = widget.album;
    final isLiked = library.isAlbumLiked(album.id);
    final theme = Theme.of(context);

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            pinned: true,
            title: Text(
              album.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
          ),
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: CachedNetworkImage(
                          imageUrl: album.thumbnailUrl,
                          width: 120,
                          height: 120,
                          fit: BoxFit.cover,
                          errorWidget: (context, _, __) => Container(
                            width: 120,
                            height: 120,
                            color: Colors.white10,
                            child: const Icon(Icons.album_rounded,
                                size: 48, color: Colors.white24),
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(album.artist,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  color: theme.colorScheme.primary,
                                )),
                            if (album.year > 0)
                              Text('${album.year}',
                                  style: theme.textTheme.bodyMedium),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                IconButton(
                                  icon: Icon(
                                    isLiked
                                        ? Icons.bookmark_rounded
                                        : Icons.bookmark_border_rounded,
                                    color: isLiked
                                        ? theme.colorScheme.primary
                                        : Colors.white54,
                                  ),
                                  onPressed: () =>
                                      library.toggleAlbumLike(album),
                                ),
                                if (_songs.isNotEmpty)
                                  FilledButton.icon(
                                    onPressed: () => context
                                        .read<PlayerProvider>()
                                        .playSong(_songs.first,
                                            queue: _songs, index: 0),
                                    icon: const Icon(Icons.play_arrow_rounded),
                                    label: const Text('Play all'),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
          if (_loading)
            const SliverFillRemaining(
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_songs.isEmpty)
            const SliverFillRemaining(
              child: Center(child: Text('No songs found')),
            )
          else
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) => SongTile(
                  song: _songs[i],
                  queue: _songs,
                  index: i,
                ),
                childCount: _songs.length,
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 80)),
        ],
      ),
    );
  }
}
