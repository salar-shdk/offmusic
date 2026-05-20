package com.offmusic.offmusic

import io.flutter.plugin.common.MethodChannel

/**
 * MethodChannel bridge that lets Flutter write to [AppLogger] and retrieve
 * the log file path so the Dart side can share it via share_plus.
 *
 * Channel: "com.offmusic.offmusic/log"
 *
 * Methods (all called from Dart):
 *   write  { level: "I"|"W"|"E"|"D", tag: String, msg: String }
 *   getFilePath → String?
 *   clear
 */
class LogChannel(channel: MethodChannel) {

    companion object {
        const val NAME = "com.offmusic.offmusic/log"
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "write" -> {
                    val level = call.argument<String>("level") ?: "I"
                    val tag   = call.argument<String>("tag")   ?: "Flutter"
                    val msg   = call.argument<String>("msg")   ?: ""
                    when (level) {
                        "D" -> AppLogger.d(tag, msg)
                        "W" -> AppLogger.w(tag, msg)
                        "E" -> AppLogger.e(tag, msg)
                        else -> AppLogger.i(tag, msg)
                    }
                    result.success(null)
                }
                "getFilePath" -> result.success(AppLogger.getLogFile()?.absolutePath)
                "clear"       -> { AppLogger.clear(); result.success(null) }
                else          -> result.notImplemented()
            }
        }
    }
}
