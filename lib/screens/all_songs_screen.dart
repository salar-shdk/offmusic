import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/song.dart';
import '../providers/library_provider.dart';
import '../widgets/song_tile.dart';

/// Full-list screen for either liked songs or downloaded songs.
class AllSongsScreen extends StatelessWidget {
  final String title;
  final bool isDownloads;

  const AllSongsScreen({
    super.key,
    required this.title,
    required this.isDownloads,
  });

  Future<void> _confirmDeleteOld(BuildContext context, int days) async {
    final label = days == 3 ? '3 days' : days == 7 ? '7 days' : days == 30 ? 'a month' : 'a year';
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete old downloads?'),
        content: Text('Remove downloads not listened to in the last $label?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm == true && context.mounted) {
      final count = await context.read<LibraryProvider>().deleteOldDownloads(days);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Removed $count download${count == 1 ? '' : 's'}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = context.watch<LibraryProvider>();
    final songs = isDownloads ? library.cachedSongs : library.likedSongs;

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: isDownloads
            ? [
                PopupMenuButton<int>(
                  icon: const Icon(Icons.delete_sweep_rounded),
                  tooltip: 'Delete old downloads',
                  onSelected: (days) => _confirmDeleteOld(context, days),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 3,   child: Text('Not played in 3 days')),
                    PopupMenuItem(value: 7,   child: Text('Not played in 7 days')),
                    PopupMenuItem(value: 30,  child: Text('Not played in a month')),
                    PopupMenuItem(value: 365, child: Text('Not played in a year')),
                  ],
                ),
              ]
            : null,
      ),
      body: songs.isEmpty
          ? Center(
              child: Text(
                isDownloads ? 'No downloaded songs' : 'No liked songs',
                style: const TextStyle(color: Colors.white38),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.only(bottom: 100),
              itemCount: songs.length,
              itemBuilder: (context, i) {
                final song = songs[i];
                if (isDownloads) {
                  return _DownloadedSongTile(
                    song: song,
                    queue: songs,
                    index: i,
                  );
                }
                return SongTile(song: song, queue: songs, index: i);
              },
            ),
    );
  }
}

class _DownloadedSongTile extends StatelessWidget {
  final Song song;
  final List<Song> queue;
  final int index;

  const _DownloadedSongTile({
    required this.song,
    required this.queue,
    required this.index,
  });

  Future<void> _confirmRemove(BuildContext context) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Remove download?'),
        content: Text(
          '"${song.title}" will be removed from your downloads. '
          'You can still stream it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirm == true && context.mounted) {
      context.read<LibraryProvider>().removeSongFromCache(song.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SongTile(
      song: song,
      queue: queue,
      index: index,
      onRemoveFromCache: () => _confirmRemove(context),
    );
  }
}
