package com.offmusic.offmusic

import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.regex.Pattern

/** Result of a stream resolution: URL and its container MIME type. */
data class StreamResult(val url: String, val mimeType: String) {
    /** File extension matching the container: ".m4a" for mp4, ".webm" for webm. */
    val fileExtension: String get() = if (mimeType.contains("mp4")) ".m4a" else ".webm"
}

/**
 * Resolves a YouTube video ID → playable audio stream URL.
 *
 * Uses Android's native HTTP stack (java.net.HttpURLConnection) instead of OkHttp — this matches
 * what musike uses via CapacitorHttp and avoids OkHttp's distinctive HTTP/2 fingerprint that
 * triggers YouTube's bot detection ("Sign in to confirm you're not a bot").
 *
 * Clients tried in order:
 *   1. VISIONOS (Apple Vision Pro app, ID 101): CDN URLs work without a PO token.
 *   2. iOS (iPhone app, ID 5): fallback, CDN limited to ~1 MB without PO token.
 *   3. ANDROID_VR (Oculus Quest 3, ID 28): last resort, same CDN limitation as iOS.
 *
 * MUST be called on a background thread.
 */
object StreamResolver {

    // InnerTube API key used by all clients — the same key youtubei.js / musike sends.
    private const val API_KEY = "AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w"
    private const val PLAYER_URL = "https://www.youtube.com/youtubei/v1/player?key=$API_KEY&prettyPrint=false"

    private const val VR_VERSION = "1.65.10"
    private const val VR_UA = "com.google.android.apps.youtube.vr.oculus/$VR_VERSION (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
    private const val DESKTOP_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"

    private val VISITOR_DATA_RE = Pattern.compile(""""VISITOR_DATA"\s*:\s*"([^"]+)"""")

    @Volatile private var visitorData: String? = null
    private val visitorDataLock = Any()

    fun clearSession() {
        visitorData = null
        AppLogger.i("StreamResolver", "Session cleared")
    }

    // ── Android native HTTP (matches musike's CapacitorHttp) ─────────────────

    /**
     * POST to the InnerTube player endpoint using Android's HttpURLConnection.
     * This avoids OkHttp's HTTP/2 fingerprint which YouTube's bot-detection flags.
     */
    private fun postInnerTube(body: String, ua: String, visitorId: String?): JSONObject {
        val conn = URL(PLAYER_URL).openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.connectTimeout = 12_000
            conn.readTimeout = 12_000
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.setRequestProperty("User-Agent", ua)
            conn.setRequestProperty("Origin", "https://www.youtube.com")
            if (visitorId != null) conn.setRequestProperty("X-Goog-Visitor-Id", visitorId)
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            if (code !in 200..299) throw Exception("HTTP $code")
            return JSONObject(conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() })
        } finally {
            conn.disconnect()
        }
    }

    private fun fetchVisitorData(): String? {
        visitorData?.let { return it }
        return synchronized(visitorDataLock) {
            visitorData ?: run {
                try {
                    val conn = URL("https://www.youtube.com/").openConnection() as HttpURLConnection
                    try {
                        conn.connectTimeout = 10_000
                        conn.readTimeout = 10_000
                        conn.setRequestProperty("User-Agent", DESKTOP_UA)
                        conn.setRequestProperty("Accept-Language", "en-US,en;q=0.9")
                        val html = conn.inputStream.bufferedReader().use { it.readText() }
                        val m = VISITOR_DATA_RE.matcher(html)
                        (if (m.find()) m.group(1) else null)
                    } finally {
                        conn.disconnect()
                    }
                } catch (e: Exception) {
                    AppLogger.w("StreamResolver", "fetchVisitorData failed: ${e.message}")
                    null
                }.also { visitorData = it }
            }
        }
    }

    // ── Public API ────────────────────────────────────────────────────────────

    fun resolve(videoId: String): StreamResult {
        // Always fetch visitor data first — musike does this via Innertube.create().
        // Including it makes our request look like a real YouTubei.js session.
        if (visitorData == null) {
            visitorData = fetchVisitorData()
            AppLogger.d("StreamResolver", "visitorData=${if (visitorData != null) "ok(${visitorData!!.take(10)}…)" else "unavailable"}")
        }

        tryVisionOS(videoId)?.let { return it }
        tryIOS(videoId)?.let { return it }
        return tryAndroidVR(videoId, visitorData)
            ?: throw Exception("All clients failed for $videoId")
    }

    // ── VISIONOS client ───────────────────────────────────────────────────────
    // "visionOS" (capital OS) must match what youtubei.js sends — lowercase "visionos"
    // triggers YouTube's bot detection ("Sign in to confirm you're not a bot").

    private fun tryVisionOS(videoId: String): StreamResult? {
        val ua = "com.google.ios.youtube/19.29.1 Apple VisionPro; U; CPU OS 1_0_1_1_1 like Mac OS X;"
        val client = """{"clientName":"VISIONOS","clientVersion":"1.02","deviceMake":"Apple","deviceModel":"RealityDevice14,1","osName":"visionOS","osVersion":"1.0.1.1.1","platform":"MOBILE","userAgent":"$ua","hl":"en","gl":"US"}"""
        return tryWith(videoId, clientName = "VISIONOS", clientVersion = "1.02", clientId = "101",
            ua = ua, clientJson = client, visitorId = visitorData)
    }

    // ── iOS client ────────────────────────────────────────────────────────────

    private fun tryIOS(videoId: String): StreamResult? {
        val ver = "20.11.6"
        val ua = "com.google.ios.youtube/$ver (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)"
        val client = """{"clientName":"iOS","clientVersion":"$ver","deviceMake":"Apple","deviceModel":"iPhone10,4","osName":"iPhone","osVersion":"16.7.7.20H330","userAgent":"$ua","hl":"en","gl":"US"}"""
        return tryWith(videoId, clientName = "iOS", clientVersion = ver, clientId = "5",
            ua = ua, clientJson = client, visitorId = visitorData)
    }

    // ── ANDROID_VR fallback ───────────────────────────────────────────────────

    private fun tryAndroidVR(videoId: String, vd: String?): StreamResult? {
        val client = """{"clientName":"ANDROID_VR","clientVersion":"$VR_VERSION","deviceMake":"Oculus","deviceModel":"Quest 3","androidSdkVersion":32,"osName":"Android","osVersion":"12L","userAgent":"$VR_UA","hl":"en","gl":"US"}"""
        return tryWith(videoId, clientName = "ANDROID_VR", clientVersion = VR_VERSION, clientId = "28",
            ua = VR_UA, clientJson = client, visitorId = vd)
    }

    // ── shared resolution logic ───────────────────────────────────────────────

    private fun tryWith(
        videoId: String,
        clientName: String,
        clientVersion: String,
        clientId: String,
        ua: String,
        clientJson: String,
        visitorId: String?,
    ): StreamResult? {
        val body = """{"videoId":"$videoId","context":{"client":$clientJson},"playbackContext":{"contentPlaybackContext":{"html5Preference":"HTML5_PREF_WANTS"}},"contentCheckOk":true,"racyCheckOk":true}"""

        val data = try {
            postInnerTube(body, ua, visitorId)
        } catch (e: Exception) {
            AppLogger.w("StreamResolver", "$clientName network error for $videoId: ${e.message}")
            return null
        }

        val status = data.optJSONObject("playabilityStatus")?.optString("status") ?: "ERROR"
        if (status != "OK") {
            val reason = data.optJSONObject("playabilityStatus")?.optString("reason") ?: status
            if (status == "LOGIN_REQUIRED" && clientName == "ANDROID_VR") this.visitorData = null
            AppLogger.w("StreamResolver", "$clientName status=$status reason=$reason for $videoId")
            return null
        }

        val formats = data.optJSONObject("streamingData")?.optJSONArray("adaptiveFormats")
            ?: return null

        var bestMp4: JSONObject? = null
        var bestWebm: JSONObject? = null
        for (i in 0 until formats.length()) {
            val fmt = formats.optJSONObject(i) ?: continue
            val mime = fmt.optString("mimeType")
            if (!mime.startsWith("audio/")) continue
            val url = fmt.optString("url").takeIf { it.isNotEmpty() } ?: continue
            val bitrate = fmt.optLong("bitrate")
            if (mime.contains("mp4")) {
                if (bestMp4 == null || bitrate > (bestMp4!!.optLong("bitrate"))) bestMp4 = fmt
            } else {
                if (bestWebm == null || bitrate > (bestWebm!!.optLong("bitrate"))) bestWebm = fmt
            }
        }

        val best = bestMp4 ?: bestWebm ?: run {
            AppLogger.w("StreamResolver", "$clientName no audio formats for $videoId")
            return null
        }
        val url = best.optString("url").takeIf { it.isNotEmpty() } ?: return null
        val mime = best.optString("mimeType").substringBefore(';').trim()
        AppLogger.i("StreamResolver", "✓ $clientName videoId=$videoId mime=$mime bitrate=${best.optLong("bitrate")}")
        return StreamResult(url = url, mimeType = mime)
    }
}
