import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'services/youtube_service.dart';
import 'services/audio_service.dart';
import 'services/cache_service.dart';
import 'services/database_service.dart';
import 'services/home_service.dart';
import 'services/lyrics_service.dart';
import 'providers/home_provider.dart';
import 'providers/player_provider.dart';
import 'providers/library_provider.dart';
import 'providers/search_provider.dart';
import 'theme/app_theme.dart';
import 'screens/home_screen.dart';
import 'screens/search_screen.dart';
import 'screens/library_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/now_playing_screen.dart';
import 'widgets/layout.dart';
import 'widgets/mini_player.dart';
import 'widgets/mini_widget.dart';
import 'widgets/desktop_title_bar.dart';
import 'services/desktop_integration.dart';

class OffMusicApp extends StatefulWidget {
  const OffMusicApp({super.key});

  @override
  State<OffMusicApp> createState() => _OffMusicAppState();
}

class _OffMusicAppState extends State<OffMusicApp> {
  late final DatabaseService _db;
  late final CacheService _cache;
  late final YouTubeService _youtube;
  late final AudioPlayerService _audioService;
  late final LyricsService _lyrics;

  @override
  void initState() {
    super.initState();
    _db = DatabaseService();
    _cache = CacheService(_db);
    _youtube = YouTubeService();
    _audioService = AudioPlayerService(
      _db,
      _cache,
      streamUrlResolver: _youtube.getStreamUrl,
    );
    _lyrics = LyricsService();
  }

  @override
  void dispose() {
    _audioService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<DatabaseService>.value(value: _db),
        Provider<YouTubeService>.value(value: _youtube),
        Provider<CacheService>.value(value: _cache),
        Provider<AudioPlayerService>.value(value: _audioService),
        ChangeNotifierProvider(
          create: (_) => PlayerProvider(_audioService, _lyrics, _db),
        ),
        if (DesktopIntegration.supported)
          ChangeNotifierProvider(
            create: (c) => DesktopIntegration(c.read<PlayerProvider>()),
          ),
        ChangeNotifierProvider(
          create: (_) => LibraryProvider(_db, _cache, _audioService),
        ),
        ChangeNotifierProvider(
          create: (_) => SearchProvider(_youtube),
        ),
        ChangeNotifierProvider(
          create: (_) => HomeProvider(HomeService(), _db, _audioService, _youtube),
        ),
      ],
      child: MaterialApp(
        title: 'offmusic',
        theme: AppTheme.dark,
        debugShowCheckedModeBanner: false,
        // Desktop: let a mouse drag horizontal lists, like a finger does.
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.stylus,
          },
        ),
        builder: DesktopIntegration.supported ? _desktopBuilder : null,
        home: const _RootScaffold(),
      ),
    );
  }
}

/// Desktop chrome around the navigator, so the title bar stays above every
/// pushed screen (e.g. Now Playing) and the mini widget replaces everything
/// while keeping the navigator state alive underneath.
Widget _desktopBuilder(BuildContext context, Widget? child) {
  final desktop = context.read<DesktopIntegration>();
  // The chrome sits outside the Navigator, so it needs its own Overlay
  // (tooltips etc.).
  return Overlay(
    initialEntries: [
      OverlayEntry(
        builder: (context) => ListenableBuilder(
          listenable: desktop,
          builder: (context, _) => Stack(
            children: [
              Offstage(
                offstage: desktop.mini,
                child: Column(
                  children: [
                    DesktopTitleBar(desktop: desktop),
                    Expanded(child: child ?? const SizedBox.shrink()),
                  ],
                ),
              ),
              if (desktop.mini) MiniWidget(desktop: desktop),
            ],
          ),
        ),
      ),
    ],
  );
}

class _RootScaffold extends StatefulWidget {
  const _RootScaffold();

  @override
  State<_RootScaffold> createState() => _RootScaffoldState();
}

class _RootScaffoldState extends State<_RootScaffold> {
  int _selectedIndex = 0;
  final _searchFocusNode = FocusNode();
  static const _linkChannel = MethodChannel('com.offmusic.offmusic/links');

  late final List<Widget> _screens;

  /// Desktop only: system media controls + mini widget window.
  DesktopIntegration? _desktop;

  @override
  void initState() {
    super.initState();
    if (DesktopIntegration.supported) {
      _desktop = context.read<DesktopIntegration>();
    }
    _screens = [
      const HomeScreen(),
      SearchScreen(externalFocusNode: _searchFocusNode),
      const LibraryScreen(),
      const SettingsScreen(),
    ];
    _initLinkHandling();
  }

  void _initLinkHandling() {
    // Handle links arriving while the app is already running
    _linkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onLink') _handleLink(call.arguments as String?);
    });
    // Handle cold-start link (app opened via a shared link)
    _linkChannel.invokeMethod<String>('getInitialLink').then((url) {
      if (url != null) _handleLink(url);
    }).catchError((_) {}); // no native link handler on desktop
  }

  Future<void> _handleLink(String? url) async {
    if (url == null || !mounted) return;
    final videoId = _extractVideoId(url);
    if (videoId == null) return;

    final youtube = context.read<YouTubeService>();
    final player = context.read<PlayerProvider>();

    final song = await youtube.getVideoDetails(videoId);
    if (song == null || !mounted) return;

    await player.playSong(song);
    if (mounted) openNowPlaying(context);
  }

  /// Extracts the video ID from a YouTube Music URL or shared text containing one.
  /// Supports: https://music.youtube.com/watch?v=VIDEO_ID
  String? _extractVideoId(String text) {
    try {
      // Find the YTM URL within any shared text (e.g. "Check this out https://...")
      final match = RegExp(r'music\.youtube\.com/watch\?[^\s]+').firstMatch(text);
      if (match == null) return null;
      final uri = Uri.parse('https://${match.group(0)}');
      return uri.queryParameters['v'];
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onNavTap(int i) {
    setState(() => _selectedIndex = i);
    if (i == 1) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _searchFocusNode.requestFocus(),
      );
    }
  }

  /// Desktop layout: side navigation, content capped to a readable width,
  /// and the player bar spanning the bottom. Mobile never takes this path.
  Widget _buildWide(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final theme = Theme.of(context);
    final extended = width >= 1100;
    const items = [
      (Icons.home_outlined, Icons.home_rounded, 'Home'),
      (Icons.search_outlined, Icons.search_rounded, 'Search'),
      (Icons.library_music_outlined, Icons.library_music_rounded, 'Library'),
      (Icons.settings_outlined, Icons.settings_rounded, 'Settings'),
    ];
    return Scaffold(
      body: Row(
        children: [
          NavigationRail(
            extended: extended,
            minExtendedWidth: 200,
            selectedIndex: _selectedIndex,
            onDestinationSelected: _onNavTap,
            labelType: extended ? null : NavigationRailLabelType.all,
            leading: Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
              child: Text(
                extended ? 'offmusic' : 'off',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            trailing: Expanded(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: IconButton(
                    tooltip: 'Mini player',
                    icon: const Icon(Icons.picture_in_picture_alt_rounded),
                    onPressed: _desktop?.enterMini,
                  ),
                ),
              ),
            ),
            destinations: [
              for (final d in items)
                NavigationRailDestination(
                  icon: Icon(d.$1),
                  selectedIcon: Icon(d.$2),
                  label: Text(d.$3),
                ),
            ],
          ),
          const VerticalDivider(width: 1, thickness: 1),
          Expanded(
            child: Column(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1200),
                      child: IndexedStack(
                        index: _selectedIndex,
                        children: _screens,
                      ),
                    ),
                  ),
                ),
                const MiniPlayer(),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _buildMain(context);
  }

  Widget _buildMain(BuildContext context) {
    if (useDesktopLayout(context)) return _buildWide(context);
    return Scaffold(
      body: Column(
        children: [
          Expanded(
            child: IndexedStack(
              index: _selectedIndex,
              children: _screens,
            ),
          ),
          const MiniPlayer(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedIndex,
        onDestinationSelected: _onNavTap,
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home_rounded),
            label: 'Home',
          ),
          NavigationDestination(
            icon: Icon(Icons.search_outlined),
            selectedIcon: Icon(Icons.search_rounded),
            label: 'Search',
          ),
          NavigationDestination(
            icon: Icon(Icons.library_music_outlined),
            selectedIcon: Icon(Icons.library_music_rounded),
            label: 'Library',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings_rounded),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}
