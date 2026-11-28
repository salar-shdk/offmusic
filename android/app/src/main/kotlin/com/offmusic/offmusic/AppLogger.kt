package com.offmusic.offmusic

import android.content.Context
import android.os.Build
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
 * so callers are never blocked by I/O.  The log file is trimmed to the newest
 * MAX_LINES lines whenever it grows beyond that limit.
 *
 * Log line format:
 *   "yyyy-MM-dd HH:mm:ss.SSS (+Δms) | L | Tag | [thread] message"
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
    private const val MAX_LINES    = 1000
    private val DATE_FMT           = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US)

    // ── State ──────────────────────────────────────────────────────────────
    @Volatile private var logFile: File? = null
    private val queue   = LinkedBlockingQueue<String>(8192)
    private val running = AtomicBoolean(false)
    private val startMs = System.currentTimeMillis()
    @Volatile private var lastLogMs = startMs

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
        val now   = System.currentTimeMillis()
        val delta = now - lastLogMs
        lastLogMs = now
        val ts     = DATE_FMT.format(Date(now))
        val thread = Thread.currentThread().name
        val line   = "$ts (+${delta}ms) | $level | $tag | [$thread] $msg\n"
        // Mirror to Logcat for IDE viewing (non-blocking)
        android.util.Log.println(
            when (level) {
                "E" -> android.util.Log.ERROR
                "W" -> android.util.Log.WARN
                "D" -> android.util.Log.DEBUG
                else -> android.util.Log.INFO
            }, "offmusic/$tag", "[$thread] $msg"
        )
        if (!queue.offer(line)) {
            // Queue full — drop the message but note it
            queue.offer("$ts (+${delta}ms) | W | AppLogger | [${thread}] queue full, message dropped\n")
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
            FileWriter(file, /* append= */ true).use { it.write(line) }
            // Trim to MAX_LINES: count lines and drop the oldest if over limit
            if (file.exists()) {
                val lines = file.readLines()
                if (lines.size > MAX_LINES) {
                    val kept = lines.takeLast(MAX_LINES)
                    file.writeText(kept.joinToString("\n") + "\n")
                }
            }
        } catch (e: Exception) {
            android.util.Log.e("AppLogger", "writeToFile failed: ${e.message}")
        }
    }
}
