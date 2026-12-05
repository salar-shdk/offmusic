import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:provider/provider.dart';
import '../models/song.dart';
import '../providers/player_provider.dart';
import '../providers/library_provider.dart';
import '../screens/now_playing_screen.dart';

class SongTile extends StatelessWidget {
  final Song song;
  final List<Song>? queue;
  final int? index;
  final VoidCallback? onMoreTap;
  final VoidCallback? onRemoveFromCache;
  /// Set when the tile is shown inside a playlist: adds a 'Remove from this
  /// playlist' entry to the right-click menu.
  final VoidCallback? onRemoveFromPlaylist;
  final bool showArtwork;
  final bool playlistMode;

  const SongTile({
    super.key,
    required this.song,
    this.queue,
    this.index,
    this.onMoreTap,
    this.onRemoveFromCache,
    this.onRemoveFromPlaylist,
    this.showArtwork = true,
    this.playlistMode = false,
  });

  RelativeRect _menuPosition(BuildContext context, Offset at) {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    return RelativeRect.fromRect(
      Rect.fromLTWH(at.dx, at.dy, 0, 0),
      Offset.zero & overlay.size,
    );
  }

  /// Right-click menu (desktop): play, queue, like, playlists, download.
  Future<void> _showContextMenu(BuildContext context, Offset at) async {
    final player = context.read<PlayerProvider>();
    final library = context.read<LibraryProvider>();
    final liked = library.isSongLiked(song.id);
    final position = _menuPosition(context, at);

    PopupMenuItem<String> item(String value, IconData icon, String label,
            {Color? color}) =>
        PopupMenuItem<String>(
          value: value,
          height: 40,
          child: Row(
            children: [
              Icon(icon, size: 20, color: color ?? Colors.white70),
              const SizedBox(width: 12),
              Text(label, style: TextStyle(color: color)),
            ],
          ),
        );

    final choice = await showMenu<String>(
      context: context,
      position: position,
      items: [
        item('play', Icons.play_arrow_rounded, 'Play'),
        item('queue', Icons.queue_music_rounded, 'Add to queue'),
        const PopupMenuDivider(),
        item(
          'like',
          liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
          liked ? 'Remove from liked songs' : 'Add to liked songs',
        ),
        item('playlist', Icons.playlist_add_rounded, 'Add to playlist...'),
        if (onRemoveFromPlaylist != null)
          item('removePlaylist', Icons.playlist_remove_rounded,
              'Remove from this playlist'),
        const PopupMenuDivider(),
        if (song.isAvailableOffline)
          item('removeDownload', Icons.delete_outline_rounded,
              'Remove download',
              color: Colors.redAccent)
        else if (!player.isCaching(song.id))
          item('download', Icons.download_rounded, 'Download'),
      ],
    );
    if (choice == null || !context.mounted) return;

    switch (choice) {
      case 'play':
        player.playSong(song,
            queue: queue, index: index, playlistMode: playlistMode);
        openNowPlaying(context);
      case 'queue':
        player.addToQueue(song);
      case 'like':
        library.toggleSongLike(song);
      case 'playlist':
        await _pickPlaylist(context, at);
      case 'removePlaylist':
        onRemoveFromPlaylist?.call();
      case 'download':
        player.cacheSong(song);
      case 'removeDownload':
        if (onRemoveFromCache != null) {
          onRemoveFromCache!();
        } else {
          library.removeSongFromCache(song.id);
        }
    }
  }

  /// Second step of "Add to playlist...": choose a playlist (or create one).
  Future<void> _pickPlaylist(BuildContext context, Offset at) async {
    final library = context.read<LibraryProvider>();
    final position = _menuPosition(context, at);
    final playlists = library.playlists;
    final id = await showMenu<String>(
      context: context,
      position: position,
      items: [
        const PopupMenuItem<String>(
          value: '__new__',
          height: 40,
          child: Row(children: [
            Icon(Icons.add_rounded, size: 20, color: Colors.white70),
            SizedBox(width: 12),
            Text('New playlist...'),
          ]),
        ),
        if (playlists.isNotEmpty) const PopupMenuDivider(),
        for (final pl in playlists)
          PopupMenuItem<String>(
            value: pl.id,
            height: 40,
            child: Row(children: [
              const Icon(Icons.playlist_play_rounded,
                  size: 20, color: Colors.white70),
              const SizedBox(width: 12),
              Flexible(child: Text(pl.name, overflow: TextOverflow.ellipsis)),
            ]),
          ),
      ],
    );
    if (id == null || !context.mounted) return;
    if (id == '__new__') {
      final controller = TextEditingController();
      final name = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('New playlist'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'Playlist name'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: const Text('Create'),
            ),
          ],
        ),
      );
      if (name == null || name.trim().isEmpty) return;
      final pl = await library.createPlaylist(name.trim());
      await library.addSongToPlaylist(pl.id, song);
    } else {
      await library.addSongToPlaylist(id, song);
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final library = context.watch<LibraryProvider>();
    final isCurrentSong = player.currentSong?.id == song.id;
    final isLiked = library.isSongLiked(song.id);
    final theme = Theme.of(context);

    return InkWell(
      onTap: () {
        context.read<PlayerProvider>().playSong(
              song,
              queue: queue,
              index: index,
              playlistMode: playlistMode,
            );
        openNowPlaying(context);
      },
      onSecondaryTapUp: (d) => _showContextMenu(context, d.globalPosition),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            if (showArtwork) ...[
              _Artwork(url: song.thumbnailUrl, isPlaying: isCurrentSong),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: isCurrentSong
                          ? theme.colorScheme.primary
                          : theme.textTheme.titleMedium?.color,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          song.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      if (song.durationSeconds > 0)
                        Text(
                          song.duration,
                          style: theme.textTheme.bodyMedium,
                        ),
                    ],
                  ),
                  if (song.playCount != null)
                    Text(
                      song.playCount!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: Colors.white38,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => library.toggleSongLike(song),
              child: Icon(
                isLiked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                size: 20,
                color: isLiked ? theme.colorScheme.primary : Colors.white38,
              ),
            ),
            const SizedBox(width: 8),
            if (onRemoveFromCache != null)
              GestureDetector(
                onTap: onRemoveFromCache,
                behavior: HitTestBehavior.opaque,
                child: const Padding(
                  padding: EdgeInsets.all(8),
                  child: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: Colors.redAccent,
                  ),
                ),
              )
            else
              _DownloadButton(song: song),
            if (onMoreTap != null) ...[
              const SizedBox(width: 4),
              GestureDetector(
                onTap: onMoreTap,
                child: const Icon(
                  Icons.more_vert_rounded,
                  size: 20,
                  color: Colors.white38,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DownloadButton extends StatelessWidget {
  final Song song;
  const _DownloadButton({required this.song});

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final theme = Theme.of(context);
    final isCaching = player.isCaching(song.id);

    if (isCaching) {
      return SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: theme.colorScheme.primary,
        ),
      );
    }

    if (song.isAvailableOffline) {
      return Icon(Icons.download_done_rounded,
          size: 20, color: theme.colorScheme.primary);
    }

    return GestureDetector(
      onTap: () => context.read<PlayerProvider>().cacheSong(song),
      child: const Icon(Icons.download_rounded, size: 20, color: Colors.white38),
    );
  }
}

class _Artwork extends StatelessWidget {
  final String url;
  final bool isPlaying;

  const _Artwork({required this.url, required this.isPlaying});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: CachedNetworkImage(
            imageUrl: url,
            width: 50,
            height: 50,
            fit: BoxFit.cover,
            errorWidget: (_, __, ___) => Container(
              width: 50,
              height: 50,
              color: Colors.white10,
              child: const Icon(Icons.music_note_rounded, size: 24, color: Colors.white24),
            ),
          ),
        ),
        if (isPlaying)
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: Container(
              width: 50,
              height: 50,
              color: Colors.black45,
              child: Icon(
                Icons.bar_chart_rounded,
                size: 24,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
          ),
      ],
    );
  }
}
