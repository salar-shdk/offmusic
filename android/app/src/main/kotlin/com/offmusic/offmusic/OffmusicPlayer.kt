@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.offmusic.offmusic

import android.content.Context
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

// 512 KB chunks for sequential range requests.
// VISIONOS URLs have no CDN restriction so all chunks succeed.
// ANDROID_VR URLs (last-resort fallback) are still limited to ~1 MB by YouTube CDN,
// but chunking lets ExoPlayer at least play the first megabyte. Without CHUNK_LENGTH
// the CDN closes an open-ended Range: bytes=0- request immediately, causing total failure.
private const val CHUNK_LENGTH = 512 * 1024L

/**
 * Native ExoPlayer instance:
 * - OkHttpDataSource with Chrome User-Agent
 * - ResolvingDataSource: video ID → YouTube stream URL (VISIONOS/iOS/ANDROID_VR client)
 * - 512 KB chunked range requests. VISIONOS CDN has no restriction so all chunks succeed.
 *   ANDROID_VR (last-resort fallback) still cuts off after ~1 MB, but chunking lets ExoPlayer
 *   at least play the first megabyte — an open-ended Range: bytes=0- request fails immediately.
 * - Audio focus and BECOMING_NOISY are delegated entirely to ExoPlayer (handleAudioFocus=true,
 *   handleAudioBecomingNoisy=true). Custom focus management caused spurious pauses because
 *   the car head unit sends permanent AUDIOFOCUS_LOSS for system sounds and never sends GAIN
 *   back — our bypass logic for isAutoConnected could get stuck, and the AudioDeviceCallback
 *   fired on any BT profile switch. ExoPlayer's built-in handling is correct and simpler.
 *
 * Current song metadata is stored in [PlayerStateStore] so it is accessible
 * to OffmusicService and PlayerBridge without any additional coupling.
 */
class OffmusicPlayer(private val context: Context) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val okClient: OkHttpClient = OkHttpClient.Builder().build()

    var onStateChange: ((Map<String, Any?>) -> Unit)? = null
    var onSkipNext: (() -> Unit)? = null
    var onSkipPrev: (() -> Unit)? = null

    // App files dir used for offline cache fallback inside the resolver.
    // Flutter's path_provider getApplicationDocumentsDirectory() == context.filesDir on Android.
    private val appFilesDir: File = context.filesDir

    // Cached stream resolution for the currently-playing song (videoId → StreamResult).
    // Cleared by play() so a new song always gets a fresh URL.
    @Volatile private var cachedStreamResult: Pair<String, StreamResult>? = null

    // Background download thread for the current song (download-first architecture).
    // Interrupted and replaced when a new song is requested.
    private var currentDownloadThread: Thread? = null

    // True while audio is being downloaded before playback starts.
    @Volatile private var isDownloading = false

    private fun cachedFileForId(videoId: String): File? {
        for (ext in listOf(".m4a", ".mp3", ".webm")) {
            val f = File(appFilesDir, "audio_cache/$videoId$ext")
            if (f.exists()) return f
        }
        return null
    }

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
            // If resolution fails (e.g. offline), fall back to the local cache
            // file if one exists — this handles the case where the Auto queue
            // was built with a video-ID URI for a song that was cached later.
            val streamResult = try {
                // Return cached URL if still for this song — avoids a ~600ms YouTube
                // InnerTube API call for every 512 KB chunk ExoPlayer requests.
                val hit = cachedStreamResult?.takeIf { it.first == songId }?.second
                if (hit != null) {
                    AppLogger.d("Player", "resolver: cache hit videoId=${songId.take(11)}")
                    hit
                } else {
                    AppLogger.d("Player", "resolver: resolving videoId=${songId.take(11)}")
                    StreamResolver.resolve(songId).also { result ->
                        cachedStreamResult = Pair(songId, result)
                    }
                }
            } catch (e: Exception) {
                cachedStreamResult = null
                val cached = cachedFileForId(songId)
                if (cached != null) {
                    AppLogger.w("Player", "resolver: StreamResolver failed for ${songId.take(11)}, using cached file: ${e.message}")
                    return@Factory dataSpec.withUri(Uri.fromFile(cached))
                }
                AppLogger.e("Player", "resolver: StreamResolver failed for ${songId.take(11)} and no cache: ${e.message}")
                throw e
            }

            dataSpec.withUri(streamResult.url.toUri())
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
            /* handleAudioFocus= */ true,
        )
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
                    val cause  = error.cause
                    val cause2 = cause?.cause
                    AppLogger.e("Player",
                        "playerError code=${error.errorCode} msg=${error.message}" +
                        " | cause=${cause?.javaClass?.simpleName}: ${cause?.message}" +
                        " | cause2=${cause2?.javaClass?.simpleName}: ${cause2?.message}" +
                        " | uri=${player.currentMediaItem?.localConfiguration?.uri}"
                    )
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
     * Play a song.
     *
     * Cached: play immediately from local file.
     * Online: download the full audio first (a few seconds), then play from local file.
     * This avoids all CDN streaming restrictions — ExoPlayer always plays local files.
     * Shows isLoading/isBuffering in Flutter UI while downloading.
     */
    fun play(
        videoId: String,
        filePath: String? = null,
        title: String = "",
        artist: String = "",
        thumbnailUrl: String = "",
    ) = mainHandler.post {
        // Cancel any active download for the previous song.
        currentDownloadThread?.interrupt()
        currentDownloadThread = null
        isDownloading = false
        cachedStreamResult = null

        PlayerStateStore.videoId         = videoId
        PlayerStateStore.title           = title
        PlayerStateStore.artist          = artist
        PlayerStateStore.thumbnailUrl    = thumbnailUrl
        lastLyricIdx = -2

        // ── Cached / local file — play immediately ───────────────────────────
        val localPath = filePath?.takeIf { it.isNotBlank() }
            ?: cachedFileForId(videoId)?.path

        if (localPath != null) {
            AppLogger.i("Player", "play() cached videoId=${videoId.take(11)} title=$title")
            PlayerStateStore.cachedAudioPath = localPath
            startExoPlayer(videoId, Uri.fromFile(File(localPath)), title, artist, thumbnailUrl)
            return@post
        }

        // ── Online song — download first, then play from local file ──────────
        // Show loading immediately so the Flutter UI shows a spinner.
        PlayerStateStore.cachedAudioPath = null
        isDownloading = true
        emitState()
        AppLogger.i("Player", "play() online videoId=${videoId.take(11)} — downloading first")

        val t = Thread {
            try {
                // downloadAudio() = StreamResolver.resolve() + HttpURLConnection range download.
                // Both use Android's native HTTP stack (same as musike's CapacitorHttp).
                val destPath = File(appFilesDir, "audio_cache/$videoId.m4a").path
                val actualPath = downloadAudio(videoId, destPath)

                mainHandler.post {
                    if (Thread.currentThread().isInterrupted) return@post
                    isDownloading = false
                    AppLogger.i("Player", "play() download done → playing: $actualPath")
                    PlayerStateStore.cachedAudioPath = actualPath
                    // Tell Flutter to persist the cache entry in its DB.
                    onStateChange?.invoke(mapOf(
                        "command"  to "streamCached",
                        "videoId"  to videoId,
                        "filePath" to actualPath,
                    ))
                    startExoPlayer(videoId, Uri.fromFile(File(actualPath)), title, artist, thumbnailUrl)
                }
            } catch (e: InterruptedException) {
                AppLogger.d("Player", "download interrupted for ${videoId.take(11)}")
            } catch (e: Exception) {
                AppLogger.e("Player", "download failed for ${videoId.take(11)}: ${e.message}")
                mainHandler.post {
                    isDownloading = false
                    onStateChange?.invoke(mapOf(
                        "error" to "Download failed: ${e.message}",
                        "isPlaying" to false, "isLoading" to false, "isBuffering" to false,
                        "position" to 0L, "duration" to 0L,
                    ))
                }
            }
        }
        currentDownloadThread = t
        t.start()
    }

    private fun startExoPlayer(
        videoId: String,
        uri: Uri,
        title: String,
        artist: String,
        thumbnailUrl: String,
    ) {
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
        currentDownloadThread?.interrupt()
        currentDownloadThread = null
        isDownloading = false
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
    /**
     * Download a song and return the actual file path used (extension matches the
     * stream container: .m4a for AAC/MP4, .webm for Opus/WebM).
     */
    fun downloadAudio(videoId: String, destPath: String): String {
        val stream = StreamResolver.resolve(videoId)
        val actualPath = destPath.substringBeforeLast('.', destPath) + stream.fileExtension
        val dest = File(actualPath)
        dest.parentFile?.mkdirs()
        AppLogger.i("Player", "downloadAudio videoId=${videoId.take(11)} mime=${stream.mimeType} → $actualPath")

        // Probe content length. Uses HttpURLConnection (Android native HTTP stack),
        // matching musike's CapacitorHttp — same TLS/HTTP fingerprint as a real app.
        val contentLength: Long = try {
            cdnGet(stream.url, 0L, 0L).let { (code, _, headers) ->
                if (code !in 200..206) return@let -1L
                headers["Content-Range"]?.substringAfterLast('/')?.trim()?.toLongOrNull()
                    ?: headers["Content-Length"]?.toLongOrNull()
                    ?: -1L
            }
        } catch (_: Exception) { -1L }

        try {
            if (contentLength > 0) {
                // Parallel chunk download — 6 threads × 2 MB chunks (fast, like aria2c)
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
                            val (code, bytes, _) = cdnGet(stream.url, start, end)
                            if (code !in 200..206) throw Exception("HTTP $code on chunk $i")
                            channel.write(java.nio.ByteBuffer.wrap(bytes), start)
                        }
                    }
                    try { futures.forEach { it.get() } }
                    finally { executor.shutdown() }
                }
            } else {
                // Fallback: single-connection download
                val (code, bytes, _) = cdnGet(stream.url, -1L, -1L)
                if (code !in 200..206) throw Exception("HTTP $code")
                dest.writeBytes(bytes)
            }
        } catch (e: Exception) {
            dest.delete()
            throw e
        }
        return actualPath
    }

    /**
     * HTTP GET to YouTube CDN using Android's native HttpURLConnection.
     * range: start=-1 means no Range header (full download).
     */
    private data class CdnResponse(val code: Int, val bytes: ByteArray, val headers: Map<String, String>)

    private fun cdnGet(url: String, start: Long, end: Long): CdnResponse {
        val conn = java.net.URL(url).openConnection() as java.net.HttpURLConnection
        try {
            conn.requestMethod = "GET"
            conn.connectTimeout = 15_000
            conn.readTimeout = 30_000
            conn.setRequestProperty("User-Agent", CHROME_UA)
            if (start >= 0) conn.setRequestProperty("Range", "bytes=$start-$end")
            val code = conn.responseCode
            val headers = mutableMapOf<String, String>()
            conn.headerFields.forEach { (k, v) -> if (k != null) headers[k] = v.first() }
            val bytes = if (code in 200..206) conn.inputStream.readBytes() else ByteArray(0)
            return CdnResponse(code, bytes, headers)
        } finally {
            conn.disconnect()
        }
    }

    private fun emitState() {
        val dur = exoPlayer.duration.takeIf { it != C.TIME_UNSET } ?: 0L
        val buffering = isDownloading || exoPlayer.playbackState == Player.STATE_BUFFERING
        onStateChange?.invoke(mapOf(
            "isPlaying"    to exoPlayer.isPlaying,
            "isBuffering"  to buffering,
            "isLoading"    to buffering,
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
