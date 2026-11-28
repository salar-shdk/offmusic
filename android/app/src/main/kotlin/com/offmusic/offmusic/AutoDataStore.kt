package com.offmusic.offmusic

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * In-process singleton holding browse-tree data pushed from Flutter via
 * PlayerBridge. Both PlayerBridge (writer) and OffmusicService (reader)
 * share this without any IPC overhead.
 *
 * Data is also persisted to SharedPreferences so Android Auto can browse
 * immediately on cold start before Flutter has had time to push fresh data.
 */
object AutoDataStore {

    data class AutoSong(
        val id: String,
        val title: String,
        val artist: String,
        val thumbnailUrl: String,
        val cachedAudioPath: String? = null,
    )

    data class AutoPlaylist(
        val id: String,
        val name: String,
        val songs: List<AutoSong>,
    )

    data class AutoCategory(
        val id: String,
        val name: String,
        val songs: List<AutoSong>,
    )

    data class LyricLine(
        val timestampMs: Long,
        val text: String,
    )

    @Volatile var quickPicks:           List<AutoSong>     = emptyList()
    @Volatile var likedSongs:           List<AutoSong>     = emptyList()
    @Volatile var playlists:            List<AutoPlaylist> = emptyList()
    @Volatile var categories:           List<AutoCategory> = emptyList()
    @Volatile var lyricsWithTimestamps: List<LyricLine>    = emptyList()
    @Volatile var showAutoLyrics:       Boolean            = false
    @Volatile var autoPlayOnConnect:    Boolean            = false

    private const val PREFS_NAME   = "offmusic_auto"
    private const val KEY_QUICK    = "quick_picks"
    private const val KEY_LIKED    = "liked_songs"
    private const val KEY_PLAYLISTS = "playlists"
    private const val KEY_CATEGORIES = "categories"

    // ── Persistence ───────────────────────────────────────────────────────

    /** Load all browse data from SharedPreferences. Call on service onCreate(). */
    fun loadFromPrefs(context: Context) {
        try {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            prefs.getString(KEY_QUICK, null)?.let { quickPicks = parseSongs(it) }
            prefs.getString(KEY_LIKED, null)?.let { likedSongs = parseSongs(it) }
            prefs.getString(KEY_PLAYLISTS, null)?.let { playlists = parsePlaylists(it) }
            prefs.getString(KEY_CATEGORIES, null)?.let { categories = parseCategories(it) }
            AppLogger.d("AutoDataStore", "Loaded from prefs: quickPicks=${quickPicks.size} liked=${likedSongs.size} playlists=${playlists.size} categories=${categories.size}")
        } catch (e: Exception) {
            AppLogger.w("AutoDataStore", "loadFromPrefs failed: ${e.message}")
        }
    }

    fun persistQuickPicks(context: Context)  = persist(context, KEY_QUICK,     serializeSongs(quickPicks))
    fun persistLikedSongs(context: Context)  = persist(context, KEY_LIKED,     serializeSongs(likedSongs))
    fun persistPlaylists(context: Context)   = persist(context, KEY_PLAYLISTS, serializePlaylists(playlists))
    fun persistCategories(context: Context)  = persist(context, KEY_CATEGORIES, serializeCategories(categories))

    private fun persist(context: Context, key: String, json: String) {
        try {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit().putString(key, json).apply()
        } catch (e: Exception) {
            AppLogger.w("AutoDataStore", "persist($key) failed: ${e.message}")
        }
    }

    // ── JSON serialization ────────────────────────────────────────────────

    private fun serializeSongs(songs: List<AutoSong>): String =
        JSONArray().apply { songs.forEach { put(songToJson(it)) } }.toString()

    private fun serializePlaylists(pls: List<AutoPlaylist>): String =
        JSONArray().apply {
            pls.forEach { pl ->
                put(JSONObject().apply {
                    put("id", pl.id); put("name", pl.name)
                    put("songs", JSONArray().apply { pl.songs.forEach { put(songToJson(it)) } })
                })
            }
        }.toString()

    private fun serializeCategories(cats: List<AutoCategory>): String =
        JSONArray().apply {
            cats.forEach { c ->
                put(JSONObject().apply {
                    put("id", c.id); put("name", c.name)
                    put("songs", JSONArray().apply { c.songs.forEach { put(songToJson(it)) } })
                })
            }
        }.toString()

    private fun songToJson(s: AutoSong) = JSONObject().apply {
        put("id", s.id); put("title", s.title); put("artist", s.artist)
        put("thumbnailUrl", s.thumbnailUrl)
        s.cachedAudioPath?.let { put("cachedAudioPath", it) }
    }

    // ── JSON deserialization ──────────────────────────────────────────────

    private fun parseSongs(json: String): List<AutoSong> {
        val arr = JSONArray(json)
        return (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            AutoSong(
                id = o.optString("id"), title = o.optString("title"),
                artist = o.optString("artist"), thumbnailUrl = o.optString("thumbnailUrl"),
                cachedAudioPath = o.optString("cachedAudioPath").takeIf { it.isNotEmpty() },
            )
        }
    }

    private fun parsePlaylists(json: String): List<AutoPlaylist> {
        val arr = JSONArray(json)
        return (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            AutoPlaylist(
                id = o.optString("id"), name = o.optString("name"),
                songs = parseSongs(o.optJSONArray("songs")?.toString() ?: "[]"),
            )
        }
    }

    private fun parseCategories(json: String): List<AutoCategory> {
        val arr = JSONArray(json)
        return (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            AutoCategory(
                id = o.optString("id"), name = o.optString("name"),
                songs = parseSongs(o.optJSONArray("songs")?.toString() ?: "[]"),
            )
        }
    }
}
