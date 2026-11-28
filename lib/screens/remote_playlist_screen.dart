import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:provider/provider.dart';
import '../models/song.dart';
import '../providers/library_provider.dart';
import '../providers/player_provider.dart';
import '../services/youtube_service.dart';
import '../widgets/song_tile.dart';

/// Shows songs inside a YouTube Music public playlist and lets the user
/// import it as a local playlist.
class RemotePlaylistScreen extends StatefulWidget {
  final RemotePlaylist playlist;

  const RemotePlaylistScreen({super.key, required this.playlist});

  @override
  State<RemotePlaylistScreen> createState() => _RemotePlaylistScreenState();
}

class _RemotePlaylistScreenState extends State<RemotePlaylistScreen> {
  List<Song> _songs = [];
  bool _loading = true;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    _loadSongs();
  }

  Future<void> _loadSongs() async {
    final yt = context.read<YouTubeService>();
    final songs = await yt.getMusicPlaylistSongs(widget.playlist.browseId);
    if (mounted) {
      setState(() {
        _songs = songs;
        _loading = false;
      });
    }
  }

  Future<void> _import() async {
    if (_importing || _songs.isEmpty) return;
    setState(() => _importing = true);
    final library = context.read<LibraryProvider>();
    try {
      final pl = await library.createPlaylist(
        widget.playlist.title,
        description: widget.playlist.subtitle,
      );
      for (final song in _songs) {
        await library.addSongToPlaylist(pl.id, song);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'Imported "${widget.playlist.title}" (${_songs.length} songs)'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Import failed: $e')));
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pl = widget.playlist;
    final theme = Theme.of(context);

    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            pinned: true,
            title: Text(
              pl.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: pl.thumbnailUrl.isNotEmpty
                        ? CachedNetworkImage(
                            imageUrl: pl.thumbnailUrl,
                            width: 120,
                            height: 120,
                            fit: BoxFit.cover,
                            errorWidget: (context, error, stackTrace) =>
                                _thumbPlaceholder(),
                          )
                        : _thumbPlaceholder(),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (pl.subtitle.isNotEmpty)
                          Text(
                            pl.subtitle,
                            style: theme.textTheme.bodyMedium?.copyWith(
                                color: Colors.white70),
                            maxLines: 3,
                          ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            if (_songs.isNotEmpty)
                              FilledButton.icon(
                                onPressed: () => context
                                    .read<PlayerProvider>()
                                    .playSong(_songs.first,
                                        queue: _songs, index: 0),
                                icon: const Icon(Icons.play_arrow_rounded),
                                label: const Text('Play all'),
                              ),
                            const SizedBox(width: 8),
                            if (_importing)
                              const SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2),
                              )
                            else
                              IconButton(
                                icon: const Icon(Icons.playlist_add_rounded),
                                tooltip: 'Import as local playlist',
                                onPressed: _songs.isEmpty ? null : _import,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SliverPadding(padding: EdgeInsets.only(top: 8)),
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
                (context, i) =>
                    SongTile(song: _songs[i], queue: _songs, index: i),
                childCount: _songs.length,
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 80)),
        ],
      ),
    );
  }

  Widget _thumbPlaceholder() => Container(
        width: 120,
        height: 120,
        color: Colors.white10,
        child: const Icon(Icons.queue_music_rounded,
            size: 48, color: Colors.white24),
      );
}
