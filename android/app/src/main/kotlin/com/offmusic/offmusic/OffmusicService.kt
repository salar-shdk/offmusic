@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.offmusic.offmusic

import android.app.PendingIntent
import android.net.Uri
import java.io.File
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.core.net.toUri
import androidx.media3.common.Player
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.session.CommandButton
import androidx.media3.session.DefaultMediaNotificationProvider
import androidx.media3.session.LibraryResult
import androidx.media3.session.MediaLibraryService
import androidx.media3.session.MediaLibraryService.LibraryParams
import androidx.media3.session.MediaLibraryService.MediaLibrarySession
import androidx.media3.session.MediaSession
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionResult
import com.google.common.collect.ImmutableList
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture

/**
 * MediaLibraryService that drives both the standard media notification and
 * Android Auto's browse tree.
 *
 * ── Pause / resume policy ─────────────────────────────────────────────────
 *
 * Bluetooth / headphone disconnect:
 *   ExoPlayer handles this natively via setHandleAudioBecomingNoisy(true).
 *   When audio output becomes "noisy" (BT A2DP removed, headphones unplugged,
 *   Android Auto BT session ends), ExoPlayer pauses itself. No custom
 *   AudioDeviceCallback is needed — that approach was too broad and fired for
 *   unrelated device changes (BT watches, temporary routing glitches), causing
 *   spurious pauses and the "resume button does nothing" bug.
 *
 * Android Auto session disconnect (USB / WiFi projection):
 *   For Auto connections that don't go through BT A2DP (USB cable, WiFi
 *   projection), AUDIO_BECOMING_NOISY may not fire. BrowseCallback.onDisconnected
 *   handles this: it records the disconnect time and immediately pauses.
 *
 * Android Auto auto-resume on connect:
 *   Allowed only when AutoDataStore.autoPlayOnConnect is enabled AND at least
 *   PlayerStateStore.RESUME_COOLDOWN_MS (30 s) have elapsed since the last
 *   disconnect. The 30 s window covers the full Auto multi-cycle disconnect
 *   handshake (~8-10 s of rapid onDisconnected / onConnect cycles) so those
 *   reconnects are never mistaken for a fresh session.
 *
 * Browse tree:
 *   root → [Home, Quick Picks, Playlists, Liked Songs]
 *   Home → [first-10 quick picks | playlists (folders) | categories (stations)]
 *   Quick Picks → all quick pick songs
 *   Playlists   → user playlists (folders) → songs
 *   Liked Songs → liked songs
 */
class OffmusicService : MediaLibraryService() {

    private var session: MediaLibrarySession? = null
    private var browseCallback: BrowseCallback? = null

    // Logging-only receiver for AUDIO_BECOMING_NOISY — ExoPlayer handles the
    // actual pause; we just record when the event fires so we can correlate it
    // with player state changes in the debug log.
    private val noisyLogReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                val player = sharedPlayer?.exoPlayer
                AppLogger.w("Service", "AUDIO_BECOMING_NOISY received | isPlaying=${player?.isPlaying} state=${player?.playbackState} → ExoPlayer will auto-pause")
            }
        }
    }

    companion object {
        @Volatile var sharedPlayer:  OffmusicPlayer?      = null
        @Volatile var sharedSession: MediaLibrarySession? = null

        // Browse node IDs
        const val ROOT_ID          = "root"
        const val NODE_HOME        = "node_home"
        const val NODE_QUICK       = "node_quick_picks"
        const val NODE_PLAYLISTS   = "node_playlists"
        const val NODE_LIKED       = "node_liked"
        const val PREFIX_PLAYLIST  = "playlist_"
        const val PREFIX_SONG      = "song_"
        const val PREFIX_CATEGORY  = "category_"
        const val PREFIX_SHUFFLE   = "shuffle_playlist_"

        // Custom action command
        const val CMD_TOGGLE_LYRICS = "com.offmusic.offmusic.TOGGLE_LYRICS"

        // Content-style hint constants (Android Auto browse UI)
        const val HINT_PLAYABLE  = "android.media.browse.CONTENT_STYLE_PLAYABLE_HINT"
        const val HINT_BROWSABLE = "android.media.browse.CONTENT_STYLE_BROWSABLE_HINT"
        const val HINT_GROUP     = "android.media.browse.CONTENT_STYLE_GROUP_TITLE_HINT"
        const val STYLE_LIST     = 1
        const val STYLE_GRID     = 2
    }

    override fun onCreate() {
        super.onCreate()
        AppLogger.i("Service", "onCreate()")
        @Suppress("UnspecifiedRegisterReceiverFlag")
        registerReceiver(noisyLogReceiver, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
        tryCreateSession()
    }

    /**
     * Called every time startService() is invoked — including when PlayerBridge
     * sets sharedPlayer and starts the service after Android Auto already started
     * it (service was running, onCreate skipped). Creates the session if needed.
     */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val result = super.onStartCommand(intent, flags, startId)
        if (session == null) tryCreateSession()
        return result
    }

    private fun tryCreateSession() {
        if (session != null) return
        if (sharedPlayer == null) sharedPlayer = OffmusicPlayer(applicationContext)
        val player = sharedPlayer ?: return

        setMediaNotificationProvider(
            DefaultMediaNotificationProvider(this)
                .also { it.setSmallIcon(R.drawable.ic_notif_music) }
        )
        val activityIntent = packageManager.getLaunchIntentForPackage(packageName)
        val sessionActivity = activityIntent?.let {
            PendingIntent.getActivity(this, 0, it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val cb = BrowseCallback()
        browseCallback = cb
        val builder = MediaLibrarySession.Builder(this, player.routingPlayer, cb)
            .setId("offmusic")
        if (sessionActivity != null) builder.setSessionActivity(sessionActivity)
        session = builder.build()
        sharedSession = session
        session?.let { addSession(it) }
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaLibrarySession? = session

    override fun onTaskRemoved(rootIntent: Intent?) {
        val player = session?.player
        if (player == null || !player.isPlaying) {
            player?.stop()
            stopSelf()
        }
    }

    override fun onDestroy() {
        AppLogger.i("Service", "onDestroy()")
        try { unregisterReceiver(noisyLogReceiver) } catch (_: Exception) {}
        sharedSession = null
        session?.release()
        session = null
        super.onDestroy()
    }

    // ── Lyrics custom layout ───────────────────────────────────────────────

    private fun lyricsLayout(): List<CommandButton> {
        val showLyrics = AutoDataStore.showAutoLyrics
        return listOf(
            CommandButton.Builder()
                .setSessionCommand(SessionCommand(CMD_TOGGLE_LYRICS, Bundle.EMPTY))
                .setDisplayName(if (showLyrics) "Hide Lyrics" else "Lyrics")
                .setIconResId(R.drawable.ic_notif_music)
                .build()
        )
    }

    // ── Auto resume ────────────────────────────────────────────────────────

    /**
     * Called on the main thread when Android Auto connects and auto-play is
     * permitted by [PlayerStateStore.shouldAutoResumeOnAutoConnect].
     *
     * Resumes if ExoPlayer has a media item loaded and ready. If idle but
     * Quick Picks are available, starts the first one.
     */
    private fun resumeForAuto() {
        val player = sharedPlayer ?: run {
            AppLogger.e("Service", "resumeForAuto() — sharedPlayer is null, cannot resume")
            return
        }
        val exo = player.exoPlayer
        val stateName = when (exo.playbackState) {
            Player.STATE_IDLE      -> "IDLE"
            Player.STATE_BUFFERING -> "BUFFERING"
            Player.STATE_READY     -> "READY"
            Player.STATE_ENDED     -> "ENDED"
            else                   -> "UNKNOWN"
        }
        AppLogger.i("Service", "resumeForAuto() | exoState=$stateName isPlaying=${exo.isPlaying} videoId=${PlayerStateStore.videoId.take(11)}")
        when (exo.playbackState) {
            Player.STATE_READY     -> if (!exo.isPlaying) { AppLogger.i("Service", "resumeForAuto() → play()"); exo.play() }
            Player.STATE_BUFFERING -> { AppLogger.i("Service", "resumeForAuto() → play() (buffering)"); exo.play() }
            Player.STATE_IDLE -> {
                val lastId = PlayerStateStore.videoId
                if (lastId.isNotBlank()) {
                    // Prefer resuming the song that was actually playing before IDLE.
                    // Search known collections so we can also restore the queue.
                    val found = findSongWithQueue(lastId)
                    if (found != null) {
                        val (song, songs, idx) = found
                        val src = if (song.cachedAudioPath != null) "cache" else "stream"
                        AppLogger.i("Service", "resumeForAuto() STATE_IDLE → resuming last song ($src): ${lastId.take(11)} ${song.title} (idx=$idx in collection of ${songs.size})")
                        player.play(song.id, filePath = song.cachedAudioPath, title = song.title, artist = song.artist, thumbnailUrl = song.thumbnailUrl)
                        player.sendAutoQueue(songs, idx)
                    } else {
                        // Song not in any known collection (e.g. came from phone queue); play with stored metadata.
                        val cachedPath = PlayerStateStore.cachedAudioPath
                        val src = if (cachedPath != null) "cache" else "stream"
                        AppLogger.i("Service", "resumeForAuto() STATE_IDLE → resuming last song (no collection, $src): ${lastId.take(11)} ${PlayerStateStore.title}")
                        player.play(lastId, filePath = cachedPath, title = PlayerStateStore.title, artist = PlayerStateStore.artist, thumbnailUrl = PlayerStateStore.thumbnailUrl)
                    }
                } else if (AutoDataStore.quickPicks.isNotEmpty()) {
                    val song = AutoDataStore.quickPicks[0]
                    val src = if (song.cachedAudioPath != null) "cache" else "stream"
                    AppLogger.i("Service", "resumeForAuto() STATE_IDLE → no last song, starting first quick pick ($src): ${song.id.take(11)} ${song.title}")
                    player.play(song.id, filePath = song.cachedAudioPath, title = song.title, artist = song.artist, thumbnailUrl = song.thumbnailUrl)
                    player.sendAutoQueue(AutoDataStore.quickPicks, 0)
                } else {
                    AppLogger.w("Service", "resumeForAuto() STATE_IDLE — no last song or quick picks available")
                }
            }
            else -> AppLogger.w("Service", "resumeForAuto() — STATE_ENDED, not resuming")
        }
    }

    /**
     * Finds [videoId] in all known collections and returns the song, its
     * collection, and its index so callers can restore the queue correctly.
     */
    private fun findSongWithQueue(videoId: String): Triple<AutoDataStore.AutoSong, List<AutoDataStore.AutoSong>, Int>? {
        AutoDataStore.quickPicks.indexOfFirst { it.id == videoId }.let { idx ->
            if (idx >= 0) return Triple(AutoDataStore.quickPicks[idx], AutoDataStore.quickPicks, idx)
        }
        AutoDataStore.likedSongs.indexOfFirst { it.id == videoId }.let { idx ->
            if (idx >= 0) return Triple(AutoDataStore.likedSongs[idx], AutoDataStore.likedSongs, idx)
        }
        for (pl in AutoDataStore.playlists) {
            pl.songs.indexOfFirst { it.id == videoId }.let { idx ->
                if (idx >= 0) return Triple(pl.songs[idx], pl.songs, idx)
            }
        }
        for (cat in AutoDataStore.categories) {
            cat.songs.indexOfFirst { it.id == videoId }.let { idx ->
                if (idx >= 0) return Triple(cat.songs[idx], cat.songs, idx)
            }
        }
        return null
    }

    // ── Browse Callback ────────────────────────────────────────────────────

    inner class BrowseCallback : MediaLibrarySession.Callback {

        // Main-thread handler used only for posting resumeForAuto() from onConnect.
        private val mainHandler = Handler(Looper.getMainLooper())

        // Timestamp of the most recent Auto onConnect — used to block Gearhead's
        // automatic PLAY command that it sends within milliseconds of connecting.
        @Volatile private var lastAutoConnectMs: Long = 0L

        override fun onConnect(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): MediaSession.ConnectionResult {
            val result = super.onConnect(session, controller)
            val commands = result.availableSessionCommands.buildUpon()
                .add(SessionCommand(CMD_TOGGLE_LYRICS, Bundle.EMPTY))
                .build()
            if (isAutoController(controller)) {
                lastAutoConnectMs = android.os.SystemClock.elapsedRealtime()
                val msSince = lastAutoConnectMs - PlayerStateStore.lastDisconnectMs
                val shouldResume = PlayerStateStore.shouldAutoResumeOnAutoConnect()
                AppLogger.i("Service", "Auto onConnect | pkg=${controller.packageName} | msSinceDisconnect=$msSince | hasDisconnected=${PlayerStateStore.hasDisconnectedThisSession} | shouldAutoResume=$shouldResume | autoPlayEnabled=${AutoDataStore.autoPlayOnConnect}")
                session.setCustomLayout(lyricsLayout())
                // Auto-resume only when enough time has elapsed since the last
                // disconnect, confirming this is a fresh session — not a handshake
                // reconnect during the Auto disconnect protocol (~8-10 s).
                if (shouldResume) {
                    AppLogger.i("Service", "Auto onConnect → posting resumeForAuto()")
                    mainHandler.post { resumeForAuto() }
                } else {
                    AppLogger.i("Service", "Auto onConnect → auto-resume blocked (within cooldown or autoplay disabled)")
                }
            } else {
                AppLogger.d("Service", "Non-Auto onConnect | pkg=${controller.packageName}")
            }
            return MediaSession.ConnectionResult.accept(commands, result.availablePlayerCommands)
        }

        override fun onDisconnected(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
        ) {
            if (isAutoController(controller)) {
                val player = sharedPlayer?.exoPlayer
                AppLogger.w("Service", "Auto onDisconnected | pkg=${controller.packageName} | isPlaying=${player?.isPlaying} | state=${player?.playbackState} | videoId=${PlayerStateStore.videoId.take(11)}")
                // Record disconnect time for the cooldown gate in onConnect.
                PlayerStateStore.onDisconnect()
                AppLogger.i("Service", "PlayerStateStore.onDisconnect() called → lastDisconnectMs=${PlayerStateStore.lastDisconnectMs}")
                // Pause immediately. For BT Auto, ExoPlayer's
                // setHandleAudioBecomingNoisy has already paused at BT A2DP removal.
                // For USB / WiFi Auto, this is the authoritative pause.
                // Calling pause() when already paused is a no-op.
                AppLogger.i("Service", "Auto onDisconnected → calling sharedPlayer.pause()")
                sharedPlayer?.pause()
            } else {
                AppLogger.d("Service", "Non-Auto onDisconnected | pkg=${controller.packageName}")
            }
        }

        override fun onPlayerCommandRequest(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
            playerCommand: Int,
        ): Int {
            val isAuto = isAutoController(controller)
            // Log all commands from Auto (Gearhead) and any STOP command from anywhere.
            if (isAuto || playerCommand == Player.COMMAND_STOP) {
                val cmdName = when (playerCommand) {
                    Player.COMMAND_PLAY_PAUSE               -> "PLAY_PAUSE"
                    Player.COMMAND_STOP                     -> "STOP"
                    Player.COMMAND_SEEK_TO_DEFAULT_POSITION -> "SEEK_TO_DEFAULT"
                    Player.COMMAND_SET_MEDIA_ITEM           -> "SET_MEDIA_ITEM"
                    Player.COMMAND_CHANGE_MEDIA_ITEMS       -> "CHANGE_MEDIA_ITEMS"
                    Player.COMMAND_SEEK_TO_NEXT             -> "SEEK_TO_NEXT"
                    Player.COMMAND_SEEK_TO_PREVIOUS         -> "SEEK_TO_PREVIOUS"
                    Player.COMMAND_PREPARE                  -> "PREPARE"
                    else -> "CMD($playerCommand)"
                }
                AppLogger.d("Service", "playerCommandRequest pkg=${controller.packageName} cmd=$cmdName | state=${sharedPlayer?.exoPlayer?.playbackState} isPlaying=${sharedPlayer?.exoPlayer?.isPlaying}")
            }
            // Block Gearhead's automatic PLAY command sent on (re)connect.
            // Gearhead fires PLAY within milliseconds of connecting — user-initiated
            // play from the car's screen happens at least several seconds later.
            //   • Fresh session (no prior disconnect): block for 3 s to absorb the
            //     initial PLAY burst that would otherwise toggle music off.
            //   • After a real disconnect: Gearhead retries up to ~5 s after connect,
            //     so block for 8 s to absorb all retries.
            // This is a secondary guard — the primary guard is handleAudioFocus=false
            // in ExoPlayer which prevents audio focus gain from auto-resuming.
            if (isAuto && playerCommand == Player.COMMAND_PLAY_PAUSE) {
                val msSinceConnect = android.os.SystemClock.elapsedRealtime() - lastAutoConnectMs
                val blockWindow = if (PlayerStateStore.hasDisconnectedThisSession) 8_000L else 3_000L
                if (msSinceConnect < blockWindow) {
                    AppLogger.w("Service", "Blocking auto-PLAY from Gearhead ${msSinceConnect}ms after connect (hasDisconnected=${PlayerStateStore.hasDisconnectedThisSession} window=${blockWindow}ms)")
                    return SessionResult.RESULT_ERROR_PERMISSION_DENIED
                }
            }
            return super.onPlayerCommandRequest(session, controller, playerCommand)
        }

        override fun onCustomCommand(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
            customCommand: SessionCommand,
            args: Bundle,
        ): ListenableFuture<SessionResult> {
            if (customCommand.customAction == CMD_TOGGLE_LYRICS) {
                val wasShowing = AutoDataStore.showAutoLyrics
                AutoDataStore.showAutoLyrics = !wasShowing
                if (wasShowing) sharedPlayer?.clearSubtitle()
                sharedPlayer?.resetLyricTracking()
                if (sharedSession?.connectedControllers?.any { isAutoController(it) } == true) {
                    sharedSession?.setCustomLayout(lyricsLayout())
                }
                return Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
            }
            return super.onCustomCommand(session, controller, customCommand, args)
        }

        override fun onGetLibraryRoot(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<MediaItem>> =
            Futures.immediateFuture(
                LibraryResult.ofItem(buildFolder(ROOT_ID, "offmusic"), params)
            )

        override fun onGetChildren(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            parentId: String,
            page: Int,
            pageSize: Int,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> {
            val children = ImmutableList.copyOf(buildChildren(parentId))
            return Futures.immediateFuture(LibraryResult.ofItemList(children, params))
        }

        /**
         * Resolve media items before they reach ExoPlayer.
         *
         * Android Auto (via old MediaBrowserCompat protocol) may send items
         * with only a mediaId and no URI. We look the song up in AutoDataStore
         * and return it with the video-ID URI that ResolvingDataSource handles.
         *
         * For category / shuffle items we expand to the full song list so
         * ExoPlayer gets a proper queue.
         */
        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: List<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> {
            val firstId = mediaItems.firstOrNull()?.mediaId ?: ""

            // Shuffle playlist
            if (firstId.startsWith(PREFIX_SHUFFLE)) {
                val plId = firstId.removePrefix(PREFIX_SHUFFLE)
                val pl = AutoDataStore.playlists.find { it.id == plId }
                if (pl != null && pl.songs.isNotEmpty()) {
                    val shuffled = pl.songs.shuffled()
                    sharedPlayer?.sendAutoQueue(shuffled, 0)
                    return Futures.immediateFuture(
                        MediaSession.MediaItemsWithStartPosition(
                            shuffled.map(::buildSongItem), 0, C.TIME_UNSET)
                    )
                }
            }

            // Category station: expand to all songs in that category
            if (firstId.startsWith(PREFIX_CATEGORY)) {
                val catId = firstId.removePrefix(PREFIX_CATEGORY)
                val catSongs = AutoDataStore.categories.find { it.id == catId }?.songs
                if (!catSongs.isNullOrEmpty()) {
                    sharedPlayer?.sendAutoQueue(catSongs, 0)
                    return Futures.immediateFuture(
                        MediaSession.MediaItemsWithStartPosition(
                            catSongs.map(::buildSongItem), 0, C.TIME_UNSET)
                    )
                }
            }

            // Single song: expand to its full collection queue
            if (mediaItems.size == 1) {
                val songId = firstId.removePrefix(PREFIX_SONG)

                AutoDataStore.quickPicks.indexOfFirst { it.id == songId }.let { idx ->
                    if (idx >= 0) {
                        sharedPlayer?.sendAutoQueue(AutoDataStore.quickPicks, idx)
                        return Futures.immediateFuture(
                            MediaSession.MediaItemsWithStartPosition(
                                AutoDataStore.quickPicks.map(::buildSongItem), idx, C.TIME_UNSET)
                        )
                    }
                }
                AutoDataStore.likedSongs.indexOfFirst { it.id == songId }.let { idx ->
                    if (idx >= 0) {
                        sharedPlayer?.sendAutoQueue(AutoDataStore.likedSongs, idx)
                        return Futures.immediateFuture(
                            MediaSession.MediaItemsWithStartPosition(
                                AutoDataStore.likedSongs.map(::buildSongItem), idx, C.TIME_UNSET)
                        )
                    }
                }
                for (pl in AutoDataStore.playlists) {
                    val idx = pl.songs.indexOfFirst { it.id == songId }
                    if (idx >= 0) {
                        sharedPlayer?.sendAutoQueue(pl.songs, idx)
                        return Futures.immediateFuture(
                            MediaSession.MediaItemsWithStartPosition(
                                pl.songs.map(::buildSongItem), idx, C.TIME_UNSET)
                        )
                    }
                }
            }

            // Fallback: resolve individual items
            val resolved = mediaItems.map { item -> resolveItem(item) }
            return Futures.immediateFuture(
                MediaSession.MediaItemsWithStartPosition(resolved, startIndex, startPositionMs)
            )
        }

        override fun onAddMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: List<MediaItem>,
        ): ListenableFuture<List<MediaItem>> =
            Futures.immediateFuture(mediaItems.map { resolveItem(it) })

        private fun isAutoController(controller: MediaSession.ControllerInfo): Boolean {
            val pkg = controller.packageName
            return pkg == "com.google.android.projection.gearhead" ||
                   pkg.contains("gearhead") ||
                   pkg.contains("automotive")
        }
    }

    // ── URI resolution ─────────────────────────────────────────────────────

    private fun resolveItem(item: MediaItem): MediaItem {
        if (item.localConfiguration?.uri != null) return item
        val songId = item.mediaId.removePrefix(PREFIX_SONG)
        val song = findSongById(songId)
        return if (song != null) {
            buildSongItem(song)
        } else {
            item.buildUpon().setUri(songId.toUri()).build()
        }
    }

    private fun findSongById(songId: String): AutoDataStore.AutoSong? =
        AutoDataStore.quickPicks.find { it.id == songId }
            ?: AutoDataStore.likedSongs.find { it.id == songId }
            ?: AutoDataStore.playlists.flatMap { it.songs }.find { it.id == songId }
            ?: AutoDataStore.categories.flatMap { it.songs }.find { it.id == songId }

    // ── Browse tree builders ───────────────────────────────────────────────

    private fun buildChildren(parentId: String): List<MediaItem> = when {
        parentId == ROOT_ID -> listOf(
            buildFolder(NODE_HOME,      "Home"),
            buildFolder(NODE_QUICK,     "Quick Picks"),
            buildFolder(NODE_PLAYLISTS, "Playlists"),
            buildFolder(NODE_LIKED,     "Liked Songs"),
        )
        parentId == NODE_HOME      -> buildHomeChildren()
        parentId == NODE_QUICK     -> AutoDataStore.quickPicks.map { buildSongItem(it) }
        parentId == NODE_LIKED     -> AutoDataStore.likedSongs.map { buildSongItem(it) }
        parentId == NODE_PLAYLISTS -> AutoDataStore.playlists.map { pl ->
            buildFolder(PREFIX_PLAYLIST + pl.id, pl.name, style = STYLE_GRID)
        }
        parentId.startsWith(PREFIX_PLAYLIST) -> {
            val plId = parentId.removePrefix(PREFIX_PLAYLIST)
            val pl = AutoDataStore.playlists.find { it.id == plId }
            if (pl != null && pl.songs.isNotEmpty()) {
                listOf(buildShuffleItem(plId)) + pl.songs.map { buildSongItem(it) }
            } else emptyList()
        }
        else -> emptyList()
    }

    private fun buildHomeChildren(): List<MediaItem> {
        val items = mutableListOf<MediaItem>()
        AutoDataStore.quickPicks.take(10).forEachIndexed { i, song ->
            items += buildSongItem(song, sectionTitle = if (i == 0) "Quick Picks" else null)
        }
        if (AutoDataStore.playlists.isNotEmpty()) {
            AutoDataStore.playlists.forEachIndexed { i, pl ->
                items += buildFolder(
                    mediaId      = PREFIX_PLAYLIST + pl.id,
                    title        = pl.name,
                    style        = STYLE_GRID,
                    sectionTitle = if (i == 0) "Your Playlists" else null,
                )
            }
        }
        if (AutoDataStore.categories.isNotEmpty()) {
            AutoDataStore.categories.forEachIndexed { i, cat ->
                items += buildCategoryItem(cat,
                    sectionTitle = if (i == 0) "Browse by Category" else null)
            }
        }
        return items
    }

    private fun extras(
        playableStyle: Int? = null,
        browsableStyle: Int? = null,
        sectionTitle: String? = null,
    ): Bundle? {
        val b = Bundle()
        playableStyle?.let  { b.putInt(HINT_PLAYABLE, it) }
        browsableStyle?.let { b.putInt(HINT_BROWSABLE, it) }
        sectionTitle?.let   { b.putString(HINT_GROUP, it) }
        return if (b.isEmpty) null else b
    }

    private fun buildFolder(
        mediaId: String,
        title: String,
        style: Int = STYLE_LIST,
        sectionTitle: String? = null,
    ): MediaItem =
        MediaItem.Builder()
            .setMediaId(mediaId)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(title)
                    .setIsPlayable(false)
                    .setIsBrowsable(true)
                    .setExtras(extras(browsableStyle = style, sectionTitle = sectionTitle))
                    .build()
            )
            .build()

    private fun buildSongItem(
        song: AutoDataStore.AutoSong,
        sectionTitle: String? = null,
    ): MediaItem {
        val uri = song.cachedAudioPath?.let { Uri.fromFile(File(it)) } ?: song.id.toUri()
        return MediaItem.Builder()
            .setMediaId(PREFIX_SONG + song.id)
            .setUri(uri)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(song.title)
                    .setArtist(song.artist)
                    .setArtworkUri(song.thumbnailUrl.takeIf { it.isNotBlank() }?.toUri())
                    .setIsPlayable(true)
                    .setIsBrowsable(false)
                    .setExtras(extras(playableStyle = STYLE_LIST, sectionTitle = sectionTitle))
                    .build()
            )
            .build()
    }

    private fun buildCategoryItem(
        cat: AutoDataStore.AutoCategory,
        sectionTitle: String? = null,
    ): MediaItem =
        MediaItem.Builder()
            .setMediaId(PREFIX_CATEGORY + cat.id)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(cat.name)
                    .setIsPlayable(true)
                    .setIsBrowsable(false)
                    .setExtras(extras(playableStyle = STYLE_GRID, sectionTitle = sectionTitle))
                    .build()
            )
            .build()

    private fun buildShuffleItem(playlistId: String): MediaItem =
        MediaItem.Builder()
            .setMediaId(PREFIX_SHUFFLE + playlistId)
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle("Shuffle All")
                    .setIsPlayable(true)
                    .setIsBrowsable(false)
                    .setExtras(extras(playableStyle = STYLE_LIST))
                    .build()
            )
            .build()
}
