package com.offmusic.offmusic

import android.os.SystemClock

/**
 * Single source of truth for player state, shared across OffmusicPlayer,
 * OffmusicService, and PlayerBridge — all running in the same process.
 *
 * Song metadata is written here by OffmusicPlayer and read by emitState() so
 * Flutter always sees consistent metadata even when Android Auto initiates
 * playback independently.
 *
 * Disconnect / resume policy:
 *   When Android Auto disconnects → [onDisconnect] is called and music is paused.
 *   [hasDisconnectedThisSession] is latched to true and never cleared until the
 *   service process restarts. This prevents auto-resume from firing after any
 *   genuine disconnect — the user must press play manually.
 *
 *   Auto-resume is only allowed on the very first Auto connection in a fresh
 *   process lifetime (i.e. [hasDisconnectedThisSession] == false), so starting
 *   the car and plugging in while the app is in the background resumes music,
 *   but parking and coming back does not.
 *
 *   [lastDisconnectMs] is kept for logging / cooldown purposes.
 */
object PlayerStateStore {

    // ── Current song ──────────────────────────────────────────────────────
    @Volatile var videoId:         String  = ""
    @Volatile var title:           String  = ""
    @Volatile var artist:          String  = ""
    @Volatile var thumbnailUrl:    String  = ""
    /** Local file path when the song is cached; null means stream from YouTube. */
    @Volatile var cachedAudioPath: String? = null

    // ── Disconnect tracking ───────────────────────────────────────────────
    /** Elapsed-realtime timestamp of the most recent disconnect (for logging). */
    @Volatile var lastDisconnectMs: Long = 0L

    // ── Android Auto connection state ─────────────────────────────────────
    /** True while a gearhead client is actively connected. */
    @Volatile var isAutoConnected: Boolean = false

    /**
     * Set to true on the first [onDisconnect] call and never reset.
     * Prevents auto-resume after any genuine Android Auto disconnect.
     */
    @Volatile var hasDisconnectedThisSession: Boolean = false

    // ── API ───────────────────────────────────────────────────────────────

    fun onDisconnect() {
        lastDisconnectMs = SystemClock.elapsedRealtime()
        hasDisconnectedThisSession = true
    }

    /**
     * Returns true when Android Auto is allowed to auto-resume playback.
     *
     * Only true when [AutoDataStore.autoPlayOnConnect] is enabled AND Auto
     * has never disconnected in this process lifetime. Once a real disconnect
     * occurs the flag latches and auto-resume is permanently blocked until
     * the app process restarts.
     */
    fun shouldAutoResumeOnAutoConnect(): Boolean =
        AutoDataStore.autoPlayOnConnect && !hasDisconnectedThisSession
}
