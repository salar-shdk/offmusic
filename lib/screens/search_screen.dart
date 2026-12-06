import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/search_provider.dart';
import '../models/artist.dart';
import '../services/youtube_service.dart';
import '../widgets/song_tile.dart';
import '../widgets/album_card.dart';
import '../widgets/artist_card.dart';
import 'album_screen.dart';
import 'artist_screen.dart';
import 'remote_playlist_screen.dart';

class SearchScreen extends StatefulWidget {
  final FocusNode? externalFocusNode;

  const SearchScreen({super.key, this.externalFocusNode});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen>
    with SingleTickerProviderStateMixin {
  final _controller = TextEditingController();
  late FocusNode _focusNode;
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _focusNode = widget.externalFocusNode ?? FocusNode();
    _tabController = TabController(length: 4, vsync: this);
    _tabController.addListener(() {
      if (!_tabController.indexIsChanging) {
        context.read<SearchProvider>().setActiveTab(
              SearchTab.values[_tabController.index],
            );
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    if (widget.externalFocusNode == null) _focusNode.dispose();
    _tabController.dispose();
    super.dispose();
  }

  void _onSearch(String query) {
    context.read<SearchProvider>().search(query);
  }

  @override
  Widget build(BuildContext context) {
    final search = context.watch<SearchProvider>();
    final theme = Theme.of(context);
    final isYtMode = search.searchMode == SearchMode.youtube;

    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _controller,
          focusNode: _focusNode,
          autofocus: true,
          onChanged: _onSearch,
          onSubmitted: _onSearch,
          decoration: InputDecoration(
            hintText: isYtMode
                ? 'Search YouTube videos...'
                : 'Search songs, albums, artists...',
            hintStyle: theme.textTheme.bodyLarge?.copyWith(color: Colors.white38),
            border: InputBorder.none,
            suffixIcon: _controller.text.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.clear_rounded, size: 18),
                    onPressed: () {
                      _controller.clear();
                      context.read<SearchProvider>().clear();
                    },
                  )
                : null,
          ),
          style: theme.textTheme.bodyLarge,
        ),
        bottom: PreferredSize(
          preferredSize: Size.fromHeight(
            search.hasResults && !isYtMode ? 92 : 48,
          ),
          child: Column(
            children: [
              // Mode toggle
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Row(
                  children: [
                    _ModeChip(
                      label: 'YouTube Music',
                      icon: Icons.music_note_rounded,
                      selected: !isYtMode,
                      onTap: () => context
                          .read<SearchProvider>()
                          .setSearchMode(SearchMode.youtubeMusic),
                    ),
                    const SizedBox(width: 8),
                    _ModeChip(
                      label: 'YouTube',
                      icon: Icons.play_circle_outline_rounded,
                      selected: isYtMode,
                      onTap: () => context
                          .read<SearchProvider>()
                          .setSearchMode(SearchMode.youtube),
                    ),
                  ],
                ),
              ),
              // YTM sub-tabs (Songs / Albums / Artists)
              if (search.hasResults && !isYtMode)
                TabBar(
                  controller: _tabController,
                  // The four tabs with counts don't fit a phone's width:
                  // scroll them there instead of cutting the labels off.
                  isScrollable: MediaQuery.sizeOf(context).width < 600,
                  tabAlignment: MediaQuery.sizeOf(context).width < 600
                      ? TabAlignment.start
                      : null,
                  tabs: [
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.music_note_rounded, size: 16),
                          const SizedBox(width: 4),
                          Text('Songs (${search.songs.length})'),
                        ],
                      ),
                    ),
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.album_rounded, size: 16),
                          const SizedBox(width: 4),
                          Text('Albums (${search.albums.length})'),
                        ],
                      ),
                    ),
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.person_rounded, size: 16),
                          const SizedBox(width: 4),
                          Text('Artists (${search.artists.length})'),
                        ],
                      ),
                    ),
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.queue_music_rounded, size: 16),
                          const SizedBox(width: 4),
                          Text('Playlists (${search.playlists.length})'),
                        ],
                      ),
                    ),
                  ],
                  indicatorColor: theme.colorScheme.primary,
                  labelColor: theme.colorScheme.primary,
                  unselectedLabelColor: Colors.white54,
                  indicatorSize: TabBarIndicatorSize.tab,
                  dividerColor: Colors.transparent,
                  labelStyle:
                      const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
            ],
          ),
        ),
      ),
      body: _buildBody(search, theme),
    );
  }

  Widget _buildBody(SearchProvider search, ThemeData theme) {
    if (search.isLoading) {
      return Center(
        child: CircularProgressIndicator(color: theme.colorScheme.primary),
      );
    }

    if (search.error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.wifi_off_rounded, size: 48, color: Colors.white24),
            const SizedBox(height: 16),
            Text(search.error!, style: theme.textTheme.bodyMedium),
          ],
        ),
      );
    }

    if (!search.hasResults && search.lastQuery.isNotEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.search_off_rounded, size: 48, color: Colors.white24),
            const SizedBox(height: 16),
            Text('No results for "${search.lastQuery}"',
                style: theme.textTheme.bodyMedium),
          ],
        ),
      );
    }

    if (!search.hasResults) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.search_rounded,
                size: 64, color: Colors.white.withOpacity(0.1)),
            const SizedBox(height: 16),
            Text('Search for music', style: theme.textTheme.bodyMedium),
          ],
        ),
      );
    }

    if (search.searchMode == SearchMode.youtube) {
      return _SongsTab(songs: search.ytVideos);
    }

    return TabBarView(
      controller: _tabController,
      children: [
        _SongsTab(songs: search.songs),
        _AlbumsTab(albums: search.albums),
        _ArtistsTab(artists: search.artists),
        _PlaylistsTab(playlists: search.playlists),
      ],
    );
  }
}

class _ModeChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _ModeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? theme.colorScheme.primary.withOpacity(0.2)
              : Colors.white.withOpacity(0.05),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? theme.colorScheme.primary : Colors.white24,
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 14,
                color: selected ? theme.colorScheme.primary : Colors.white54),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: selected ? theme.colorScheme.primary : Colors.white54,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SongsTab extends StatefulWidget {
  final List songs;

  const _SongsTab({required this.songs});

  @override
  State<_SongsTab> createState() => _SongsTabState();
}

class _SongsTabState extends State<_SongsTab> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 300) {
      context.read<SearchProvider>().loadMoreSongs();
    }
  }

  @override
  Widget build(BuildContext context) {
    final search = context.watch<SearchProvider>();
    final songs = widget.songs;

    if (songs.isEmpty) {
      return const Center(child: Text('No songs found'));
    }
    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.only(bottom: 80),
      itemCount: songs.length + (search.isLoadingMore ? 1 : 0),
      itemBuilder: (context, i) {
        if (i == songs.length) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        return SongTile(
          song: songs[i],
          queue: List.from(songs),
          index: i,
        );
      },
    );
  }

}

class _AlbumsTab extends StatelessWidget {
  final List albums;

  const _AlbumsTab({required this.albums});

  @override
  Widget build(BuildContext context) {
    if (albums.isEmpty) {
      return const Center(child: Text('No albums found'));
    }
    return GridView.builder(
      padding: const EdgeInsets.all(16),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 16,
        crossAxisSpacing: 16,
        childAspectRatio: 0.75,
      ),
      itemCount: albums.length,
      itemBuilder: (context, i) {
        final album = albums[i];
        return AlbumCard(
          album: album,
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => AlbumScreen(album: album),
            ),
          ),
        );
      },
    );
  }
}

class _ArtistsTab extends StatelessWidget {
  final List<Artist> artists;

  const _ArtistsTab({required this.artists});

  @override
  Widget build(BuildContext context) {
    if (artists.isEmpty) {
      return const Center(child: Text('No artists found'));
    }
    return GridView.builder(
      padding: const EdgeInsets.all(24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 24,
        crossAxisSpacing: 16,
        childAspectRatio: 0.7,
      ),
      itemCount: artists.length,
      itemBuilder: (context, i) {
        final artist = artists[i];
        return ArtistCard(
          artist: artist,
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => ArtistScreen(artist: artist)),
          ),
        );
      },
    );
  }
}

class _PlaylistsTab extends StatelessWidget {
  final List<RemotePlaylist> playlists;

  const _PlaylistsTab({required this.playlists});

  @override
  Widget build(BuildContext context) {
    if (playlists.isEmpty) {
      return const Center(child: Text('No playlists found'));
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 80),
      itemCount: playlists.length,
      itemBuilder: (context, i) => _PlaylistResultTile(playlist: playlists[i]),
    );
  }
}

class _PlaylistResultTile extends StatelessWidget {
  final RemotePlaylist playlist;

  const _PlaylistResultTile({required this.playlist});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pl = playlist;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => RemotePlaylistScreen(playlist: pl),
        ),
      ),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: pl.thumbnailUrl.isNotEmpty
            ? Image.network(
                pl.thumbnailUrl,
                width: 52,
                height: 52,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) =>
                    _placeholderIcon(),
              )
            : _placeholderIcon(),
      ),
      title: Text(
        pl.title,
        style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        pl.subtitle,
        style: theme.textTheme.bodySmall?.copyWith(color: Colors.white54),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white24),
    );
  }

  Widget _placeholderIcon() => Container(
        width: 52,
        height: 52,
        color: Colors.white10,
        child: const Icon(Icons.queue_music_rounded, color: Colors.white24),
      );
}
