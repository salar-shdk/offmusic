package com.offmusic.offmusic

import android.content.Context
import android.os.Build
import android.os.SystemClock
import java.io.File
import java.io.FileWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Process-wide, thread-safe file logger.
 *
 * All log calls are enqueued and written by a single background daemon thread
 * so callers are never blocked by I/O.  The log file is kept under 5 MB by
 * discarding the oldest half when the limit is reached.
 *
 * Usage:
 *   AppLogger.init(context)         // call once from Application / MainActivity
 *   AppLogger.i("Tag", "message")
 *   AppLogger.e("Tag", "message", optionalThrowable)
 *   val file = AppLogger.getLogFile()
 */
object AppLogger {

    // ── Config ─────────────────────────────────────────────────────────────
    private const val FILE_NAME    = "offmusic_debug.log"
    private const val MAX_BYTES    = 5L * 1024 * 1024   // 5 MB
    private val DATE_FMT           = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US)

    // ── State ──────────────────────────────────────────────────────────────
    @Volatile private var logFile: File? = null
    private val queue   = LinkedBlockingQueue<String>(8192)
    private val running = AtomicBoolean(false)

    // ── Initialisation ─────────────────────────────────────────────────────

    /**
     * Initialise the logger. Safe to call multiple times — only the first call
     * has effect. Should be called from [MainActivity.configureFlutterEngine].
     */
    fun init(context: Context) {
        if (!running.compareAndSet(false, true)) return   // already started
        logFile = File(context.filesDir, FILE_NAME)
        startWriterThread()
        i("AppLogger", "========================================")
        i("AppLogger", "  offmusic debug log started")
        i("AppLogger", "  Android ${Build.VERSION.RELEASE} (SDK ${Build.VERSION.SDK_INT})")
        i("AppLogger", "  Device: ${Build.MANUFACTURER} ${Build.MODEL}")
        i("AppLogger", "  File: ${logFile?.absolutePath}")
        i("AppLogger", "========================================")
    }

    fun getLogFile(): File? = logFile

    // ── Log methods ────────────────────────────────────────────────────────

    fun d(tag: String, msg: String)                          = enqueue("D", tag, msg)
    fun i(tag: String, msg: String)                          = enqueue("I", tag, msg)
    fun w(tag: String, msg: String)                          = enqueue("W", tag, msg)
    fun e(tag: String, msg: String, t: Throwable? = null)    = enqueue("E", tag,
        if (t != null) "$msg | ${t.javaClass.simpleName}: ${t.message}" else msg)

    /** Clear the log file. */
    fun clear() {
        try { logFile?.writeText("") } catch (_: Exception) {}
        i("AppLogger", "--- Log cleared ---")
    }

    // ── Internal ───────────────────────────────────────────────────────────

    private fun enqueue(level: String, tag: String, msg: String) {
        val ts = DATE_FMT.format(Date())
        val elapsed = SystemClock.elapsedRealtime()
        val line = "$ts (+${elapsed}ms) | $level | $tag | $msg\n"
        // Mirror to Logcat for IDE viewing (non-blocking)
        android.util.Log.println(
            when (level) {
                "E" -> android.util.Log.ERROR
                "W" -> android.util.Log.WARN
                "D" -> android.util.Log.DEBUG
                else -> android.util.Log.INFO
            }, "offmusic/$tag", msg
        )
        if (!queue.offer(line)) {
            // Queue full — drop the message but note it
            queue.offer("$ts | W | AppLogger | queue full, message dropped\n")
        }
    }

    private fun startWriterThread() {
        Thread {
            while (running.get() || queue.isNotEmpty()) {
                try {
                    val line = queue.poll(200, TimeUnit.MILLISECONDS) ?: continue
                    writeToFile(line)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                } catch (e: Exception) {
                    android.util.Log.e("AppLogger", "Writer error: ${e.message}")
                }
            }
        }.apply {
            isDaemon = true
            name = "AppLogger-Writer"
            start()
        }
    }

    private fun writeToFile(line: String) {
        val file = logFile ?: return
        try {
            // Rotate: when size exceeds MAX_BYTES keep the newest ~half
            if (file.exists() && file.length() > MAX_BYTES) {
                val text = file.readText()
                val cut  = text.indexOf('\n', text.length / 2)
                val kept = if (cut >= 0) text.substring(cut + 1) else text
                file.writeText("=== log rotated — older entries discarded ===\n$kept")
            }
            FileWriter(file, /* append= */ true).use { it.write(line) }
        } catch (e: Exception) {
            android.util.Log.e("AppLogger", "writeToFile failed: ${e.message}")
        }
    }
}
