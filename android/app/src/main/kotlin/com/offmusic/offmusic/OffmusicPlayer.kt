@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.offmusic.offmusic

import android.content.Context
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.core.net.toUri
import java.io.File
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.ResolvingDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import okhttp3.OkHttpClient

private const val CHROME_UA =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) " +
    "AppleWebKit/537.36 (KHTML, like Gecko) " +
    "Chrome/128.0.0.0 Safari/537.36"

// Same chunk size as Kreate's PlayerModule.kt
private const val CHUNK_LENGTH = 512 * 1024L

/**
 * Native ExoPlayer instance configured identically to Kreate's PlayerModule:
 * - OkHttpDataSource with Chrome User-Agent
 * - ResolvingDataSource: video ID → deobfuscated YouTube stream URL
 * - 512 KB chunked range requests (same as Kreate)
 *
 * Current song metadata is stored in [PlayerStateStore] so it is accessible
 * to OffmusicService and PlayerBridge without any additional coupling.
 */
class OffmusicPlayer(private val context: Context) {

    private val mainHandler = Handler(Looper.getMainLooper())
    val okClient: OkHttpClient = OkHttpClient.Builder().build()

    // ── Audio focus management ────────────────────────────────────────────
    // We manage audio focus ourselves (handleAudioFocus=false in ExoPlayer)
    // so we can prevent auto-resume after an explicit disconnect/pause.
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    // True only when ExoPlayer was paused *because we lost audio focus*.
    // Stays false when paused by explicit user action or Auto disconnect.
    @Volatile private var pausedByFocusLoss = false

    private val audioFocusRequest: AudioFocusRequest by lazy {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(
                android.media.AudioAttributes.Builder()
                    .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                    .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build()
            )
            .setWillPauseWhenDucked(true)
            .setOnAudioFocusChangeListener({ focusChange ->
                mainHandler.post {
                    when (focusChange) {
                        AudioManager.AUDIOFOCUS_GAIN -> {
                            AppLogger.i("Player", "audioFocus GAIN | pausedByFocusLoss=$pausedByFocusLoss | hasDisconnected=${PlayerStateStore.hasDisconnectedThisSession}")
                            // Resume if we paused due to focus loss (e.g. navigation
                            // announcement). hasDisconnectedThisSession is intentionally
                            // NOT checked here — focus loss/gain is independent of Auto
                            // disconnect state. Blocking resume here caused music to stop
                            // permanently after any navigation sound while driving.
                            if (pausedByFocusLoss) {
                                AppLogger.i("Player", "audioFocus GAIN → resuming")
                                exoPlayer.play()
                            }
                            pausedByFocusLoss = false
                        }
                        AudioManager.AUDIOFOCUS_LOSS -> {
                            AppLogger.w("Player", "audioFocus LOSS | isPlaying=${exoPlayer.isPlaying}")
                            pausedByFocusLoss = exoPlayer.isPlaying
                            exoPlayer.pause()
                        }
                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                            AppLogger.w("Player", "audioFocus LOSS_TRANSIENT | isPlaying=${exoPlayer.isPlaying}")
                            // Keep true if already set — multiple transient losses may stack.
                            pausedByFocusLoss = pausedByFocusLoss || exoPlayer.isPlaying
                            exoPlayer.pause()
                        }
                    }
                }
            }, Handler(Looper.getMainLooper()))
            .build()
    }

    var onStateChange: ((Map<String, Any?>) -> Unit)? = null
    var onSkipNext: (() -> Unit)? = null
    var onSkipPrev: (() -> Unit)? = null

    private fun buildDataSourceFactory(): ResolvingDataSource.Factory {
        val okhttpFactory = OkHttpDataSource.Factory(okClient).setUserAgent(CHROME_UA)
        val upstreamFactory = DefaultDataSource.Factory(context, okhttpFactory)

        return ResolvingDataSource.Factory(upstreamFactory) { dataSpec ->
            val songId = dataSpec.uri.toString()

            // Local files and already-resolved URLs pass through unchanged
            if (songId.startsWith("http") || songId.startsWith("content://") ||
                songId.startsWith("file://")) {
                return@Factory dataSpec
            }

            // songId is a YouTube video ID — resolve to a stream URL.
            // This runs on ExoPlayer's loading thread (background).
            val streamUrl = StreamResolver.resolve(songId, okClient)

            // Return modified DataSpec with real URL + 512 KB range limit,
            // identical to Kreate's resolver() in PlayerModule.kt line 386-388.
            dataSpec.withUri(streamUrl.toUri())
                .subrange(dataSpec.uriPositionOffset, CHUNK_LENGTH)
        }
    }

    val exoPlayer: ExoPlayer = ExoPlayer.Builder(context)
        .setMediaSourceFactory(DefaultMediaSourceFactory(buildDataSourceFactory()))
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                .build(),
            /* handleAudioFocus= */ false,  // We manage focus ourselves via audioFocusRequest
        )
        // Automatically pause when audio output becomes "noisy" (headphone unplug,
        // Bluetooth A2DP disconnect, Android Auto BT disconnect). This is the
        // standard, reliable mechanism recommended by the Android docs and used by
        // OuterTune / InnerTune. It replaces the custom AudioDeviceCallback which
        // was too broad and fired for unrelated device changes.
        .setHandleAudioBecomingNoisy(true)
        .build()
        .also { player ->
            player.addListener(object : Player.Listener {
                override fun onIsPlayingChanged(isPlaying: Boolean) {
                    AppLogger.i("Player", "isPlayingChanged → $isPlaying | state=${playbackStateName(player.playbackState)} | videoId=${PlayerStateStore.videoId.take(11)}")
                    emitState()
                }
                override fun onPlaybackStateChanged(state: Int) {
                    AppLogger.i("Player", "playbackStateChanged → ${playbackStateName(state)} | isPlaying=${player.isPlaying} | videoId=${PlayerStateStore.videoId.take(11)}")
                    emitState()
                    if (state == Player.STATE_ENDED) {
                        AppLogger.i("Player", "songEnded → notifying Flutter")
                        mainHandler.post {
                            onStateChange?.invoke(mapOf("command" to "songEnded"))
                        }
                    }
                }
                override fun onPositionDiscontinuity(
                    old: Player.PositionInfo,
                    new: Player.PositionInfo,
                    reason: Int,
                ) = emitState()
                override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                    val reasonName = when (reason) {
                        Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST        -> "USER_REQUEST"
                        Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_FOCUS_LOSS    -> "AUDIO_FOCUS_LOSS"
                        Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_BECOMING_NOISY -> "AUDIO_BECOMING_NOISY"
                        Player.PLAY_WHEN_READY_CHANGE_REASON_REMOTE              -> "REMOTE"
                        Player.PLAY_WHEN_READY_CHANGE_REASON_END_OF_MEDIA_ITEM   -> "END_OF_MEDIA_ITEM"
                        else -> "UNKNOWN($reason)"
                    }
                    AppLogger.w("Player", "playWhenReadyChanged → $playWhenReady reason=$reasonName | state=${playbackStateName(player.playbackState)} | videoId=${PlayerStateStore.videoId.take(11)}")
                }
                override fun onPlayerError(error: PlaybackException) {
                    AppLogger.e("Player", "playerError code=${error.errorCode} msg=${error.message}")
                    emitError(error)
                }

                /**
                 * Sync PlayerStateStore when Android Auto (or any external
                 * controller) switches the media item without going through
                 * OffmusicPlayer.play(). This ensures Flutter's UI always
                 * reflects what is actually playing natively.
                 */
                override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                    val item = mediaItem ?: return
                    val newId = item.mediaId.removePrefix(OffmusicService.PREFIX_SONG)
                    if (newId.isBlank() || newId == PlayerStateStore.videoId) return
                    val reasonName = when (reason) {
                        Player.MEDIA_ITEM_TRANSITION_REASON_AUTO      -> "AUTO"
                        Player.MEDIA_ITEM_TRANSITION_REASON_SEEK      -> "SEEK"
                        Player.MEDIA_ITEM_TRANSITION_REASON_REPEAT    -> "REPEAT"
                        Player.MEDIA_ITEM_TRANSITION_REASON_PLAYLIST_CHANGED -> "PLAYLIST_CHANGED"
                        else -> "UNKNOWN($reason)"
                    }
                    AppLogger.i("Player", "mediaItemTransition reason=$reasonName newId=${newId.take(11)} title=${item.mediaMetadata.title}")
                    PlayerStateStore.videoId      = newId
                    PlayerStateStore.title        = item.mediaMetadata.title?.toString() ?: newId
                    PlayerStateStore.artist       = item.mediaMetadata.artist?.toString() ?: ""
                    PlayerStateStore.thumbnailUrl = item.mediaMetadata.artworkUri?.toString() ?: ""
                    lastLyricIdx = -2
                    emitState()
                }
            })
        }

    /**
     * ForwardingPlayer that intercepts seekToNext/seekToPrevious and routes them
     * back to Flutter instead of advancing within a single-item ExoPlayer queue.
     * Always advertises next/prev as available so the notification shows both buttons.
     */
    val routingPlayer: ForwardingPlayer = object : ForwardingPlayer(exoPlayer) {
        override fun getAvailableCommands(): Player.Commands =
            super.getAvailableCommands().buildUpon()
                .add(Player.COMMAND_SEEK_TO_NEXT)
                .add(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
                .add(Player.COMMAND_SEEK_TO_PREVIOUS)
                .add(Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
                .build()
        override fun hasNextMediaItem()     = true
        override fun hasPreviousMediaItem() = true
        override fun seekToNext()          { mainHandler.post { onSkipNext?.invoke() } }
        override fun seekToNextMediaItem() { mainHandler.post { onSkipNext?.invoke() } }
        override fun seekToPrevious()          { mainHandler.post { onSkipPrev?.invoke() } }
        override fun seekToPreviousMediaItem() { mainHandler.post { onSkipPrev?.invoke() } }
        override fun stop() {
            AppLogger.w("Player", "routingPlayer.stop() — external controller sent STOP | isPlaying=${exoPlayer.isPlaying} state=${playbackStateName(exoPlayer.playbackState)} videoId=${PlayerStateStore.videoId.take(11)}")
            super.stop()
        }
    }

    // Tracks which lyric line is currently shown in ExoPlayer's subtitle field.
    // -2 = not initialised, -1 = subtitle cleared (lyrics off or unavailable).
    private var lastLyricIdx: Int = -2

    /**
     * Called by OffmusicService when the user toggles lyrics via the custom
     * action button, so the next positionTicker tick forces a fresh update.
     */
    fun resetLyricTracking() = mainHandler.post { lastLyricIdx = -2 }

    /**
     * Update ExoPlayer's subtitle field with the current synced lyric line.
     *
     * IMPORTANT: replaceMediaItem is ONLY called when lyrics are visible and
     * the line has actually changed. Never called when lyrics are off, so
     * normal phone playback is never interrupted.
     */
    private fun updateLyricsSubtitle() {
        val lines = AutoDataStore.lyricsWithTimestamps
        if (!AutoDataStore.showAutoLyrics || lines.isEmpty()) {
            lastLyricIdx = -1
            return
        }
        val pos = exoPlayer.currentPosition
        var idx = 0
        for (i in lines.indices) {
            if (lines[i].timestampMs <= pos) idx = i else break
        }
        if (idx == lastLyricIdx) return
        lastLyricIdx = idx
        setSubtitle(lines[idx].text)
    }

    /**
     * Replaces the current MediaItem's subtitle metadata without changing the
     * URI, so ExoPlayer does not reload the media source.
     * Only call this when lyrics are actively displayed.
     */
    private fun setSubtitle(text: String) {
        val i = exoPlayer.currentMediaItemIndex
        if (i < 0) return
        val item = exoPlayer.currentMediaItem ?: return
        val updated = item.buildUpon()
            .setMediaMetadata(item.mediaMetadata.buildUpon().setSubtitle(text).build())
            .build()
        exoPlayer.replaceMediaItem(i, updated)
    }

    /** Explicitly clears the subtitle (called once when lyrics are toggled off). */
    fun clearSubtitle() = mainHandler.post { setSubtitle("") }

    // Periodic position ticker — emits state every 500 ms while the player exists.
    private val positionTicker = object : Runnable {
        override fun run() {
            emitState()
            updateLyricsSubtitle()
            mainHandler.postDelayed(this, 500)
        }
    }

    init {
        mainHandler.postDelayed(positionTicker, 500)
    }

    /**
     * Play a song. Pass [videoId] for online streaming (native resolver handles URL),
     * or [filePath] for an already-cached local file.
     */
    fun play(
        videoId: String,
        filePath: String? = null,
        title: String = "",
        artist: String = "",
        thumbnailUrl: String = "",
    ) = mainHandler.post {
        val source = if (!filePath.isNullOrBlank()) "cache" else "stream"
        AppLogger.i("Player", "play() source=$source videoId=${videoId.take(11)} title=$title")
        audioManager.requestAudioFocus(audioFocusRequest)
        pausedByFocusLoss = false  // new playback — don't carry over any stale flag
        val uri = if (!filePath.isNullOrBlank()) {
            Uri.fromFile(File(filePath))  // cached local file — bypasses resolver
        } else {
            videoId.toUri()               // video ID — resolver fetches & deobfuscates URL
        }
        // Update shared state so OffmusicService and emitState() see the new song.
        PlayerStateStore.videoId         = videoId
        PlayerStateStore.title           = title
        PlayerStateStore.artist          = artist
        PlayerStateStore.thumbnailUrl    = thumbnailUrl
        PlayerStateStore.cachedAudioPath = filePath?.takeIf { it.isNotBlank() }
        lastLyricIdx = -2 // force lyric line re-evaluation on new song
        exoPlayer.setMediaItem(
            MediaItem.Builder()
                .setMediaId(videoId)
                .setUri(uri)
                .setCustomCacheKey(videoId)
                .setMediaMetadata(
                    MediaMetadata.Builder()
                        .setTitle(title.ifBlank { videoId })
                        .setArtist(artist)
                        .setArtworkUri(thumbnailUrl.toUri().takeIf { thumbnailUrl.isNotBlank() })
                        .build()
                )
                .build()
        )
        exoPlayer.prepare()
        exoPlayer.playWhenReady = true
    }

    /**
     * Sends the full collection queue to Flutter so its UI and queue logic
     * reflect the same list that ExoPlayer is playing in Android Auto.
     */
    fun sendAutoQueue(songs: List<AutoDataStore.AutoSong>, startIndex: Int) {
        val songsData = songs.map { s ->
            mapOf("id" to s.id, "title" to s.title, "artist" to s.artist,
                "thumbnailUrl" to s.thumbnailUrl)
        }
        mainHandler.post {
            onStateChange?.invoke(mapOf(
                "command"    to "autoQueue",
                "songs"      to songsData,
                "startIndex" to startIndex,
            ))
        }
    }

    fun pause()  = mainHandler.post {
        AppLogger.i("Player", "pause() called | state=${playbackStateName(exoPlayer.playbackState)} isPlaying=${exoPlayer.isPlaying}")
        pausedByFocusLoss = false  // explicit pause — don't auto-resume on focus gain
        exoPlayer.pause()
    }

    /**
     * Resume playback. Handles all ExoPlayer states:
     * - STATE_READY / STATE_BUFFERING: just call play() (normal pause→resume)
     * - STATE_IDLE: player had an error or was stopped; re-prepare then play
     * - STATE_ENDED: song finished; seek to start and replay
     *
     * This fixes the "resume button does nothing" bug that occurs when ExoPlayer
     * moves to STATE_IDLE after a network error while the UI still shows a song.
     */
    fun resume() = mainHandler.post {
        val stateName = playbackStateName(exoPlayer.playbackState)
        AppLogger.i("Player", "resume() called | state=$stateName isPlaying=${exoPlayer.isPlaying} items=${exoPlayer.mediaItemCount}")
        when (exoPlayer.playbackState) {
            Player.STATE_IDLE -> {
                if (exoPlayer.mediaItemCount > 0) {
                    AppLogger.w("Player", "resume() in STATE_IDLE — re-preparing")
                    exoPlayer.prepare()
                    exoPlayer.play()
                } else {
                    AppLogger.w("Player", "resume() in STATE_IDLE with no media — ignoring")
                }
            }
            Player.STATE_ENDED -> {
                AppLogger.i("Player", "resume() in STATE_ENDED — seeking to 0 and replaying")
                exoPlayer.seekTo(0)
                exoPlayer.play()
            }
            else -> exoPlayer.play()
        }
    }

    fun seek(ms: Long) = mainHandler.post { exoPlayer.seekTo(ms) }
    fun stop()   = mainHandler.post {
        AppLogger.i("Player", "stop() called")
        pausedByFocusLoss = false
        audioManager.abandonAudioFocusRequest(audioFocusRequest)
        exoPlayer.stop()
    }

    private fun playbackStateName(state: Int) = when (state) {
        Player.STATE_IDLE      -> "IDLE"
        Player.STATE_BUFFERING -> "BUFFERING"
        Player.STATE_READY     -> "READY"
        Player.STATE_ENDED     -> "ENDED"
        else                   -> "UNKNOWN($state)"
    }

    /**
     * Download a song to [destPath] using parallel range requests (blocking — call from
     * background thread). YouTube CDN throttles single-connection downloads to playback speed,
     * so we use 6 concurrent range requests (like aria2c) to saturate the available bandwidth.
     */
    fun downloadAudio(videoId: String, destPath: String) {
        val url = StreamResolver.resolve(videoId, okClient)
        val dest = File(destPath)
        dest.parentFile?.mkdirs()

        // Probe for content length via a tiny range request.
        val probeReq = okhttp3.Request.Builder()
            .url(url)
            .header("User-Agent", CHROME_UA)
            .header("Range", "bytes=0-0")
            .build()
        val contentLength: Long = try {
            okClient.newCall(probeReq).execute().use { res ->
                res.header("Content-Range")
                    ?.substringAfterLast('/')
                    ?.trim()
                    ?.toLongOrNull()
                    ?: res.header("Content-Length")?.toLongOrNull()
                    ?: -1L
            }
        } catch (_: Exception) { -1L }

        if (contentLength > 0) {
            // Parallel chunk download — 6 threads × 2 MB chunks
            val chunkSize = 2 * 1024 * 1024L
            val numChunks = ((contentLength + chunkSize - 1) / chunkSize).toInt()
            val parallelism = minOf(numChunks, 6)
            val executor = java.util.concurrent.Executors.newFixedThreadPool(parallelism)

            java.io.RandomAccessFile(dest, "rw").use { raf ->
                raf.setLength(contentLength)
                val channel = raf.channel
                val futures = (0 until numChunks).map { i ->
                    val start = i * chunkSize
                    val end = minOf(start + chunkSize - 1, contentLength - 1)
                    executor.submit<Unit> {
                        val req = okhttp3.Request.Builder()
                            .url(url)
                            .header("User-Agent", CHROME_UA)
                            .header("Range", "bytes=$start-$end")
                            .build()
                        okClient.newCall(req).execute().use { res ->
                            val bytes = res.body?.bytes()
                                ?: throw Exception("Empty chunk $i")
                            channel.write(java.nio.ByteBuffer.wrap(bytes), start)
                        }
                    }
                }
                try { futures.forEach { it.get() } }
                finally { executor.shutdown() }
            }
        } else {
            // Fallback: single-connection stream (e.g. if CDN doesn't advertise length)
            val req = okhttp3.Request.Builder()
                .url(url)
                .header("User-Agent", CHROME_UA)
                .build()
            okClient.newCall(req).execute().use { res ->
                val body = res.body ?: throw Exception("Empty response body")
                body.byteStream().use { input ->
                    dest.outputStream().use { out -> input.copyTo(out) }
                }
            }
        }
    }

    private fun emitState() {
        val dur = exoPlayer.duration.takeIf { it != C.TIME_UNSET } ?: 0L
        onStateChange?.invoke(mapOf(
            "isPlaying"    to exoPlayer.isPlaying,
            "isBuffering"  to (exoPlayer.playbackState == Player.STATE_BUFFERING),
            "isLoading"    to (exoPlayer.playbackState == Player.STATE_BUFFERING),
            "position"     to exoPlayer.currentPosition,
            "duration"     to dur,
            // Always include song metadata so Flutter can restore state when
            // the app is reopened while music is playing in the background.
            "videoId"      to PlayerStateStore.videoId,
            "title"        to PlayerStateStore.title,
            "artist"       to PlayerStateStore.artist,
            "thumbnailUrl" to PlayerStateStore.thumbnailUrl,
        ))
    }

    private fun emitError(error: PlaybackException) {
        onStateChange?.invoke(mapOf(
            "error"       to "ExoPlayer error ${error.errorCode}: ${error.message}",
            "isPlaying"   to false,
            "isLoading"   to false,
            "isBuffering" to false,
            "position"    to exoPlayer.currentPosition,
            "duration"    to 0L,
        ))
    }
}
