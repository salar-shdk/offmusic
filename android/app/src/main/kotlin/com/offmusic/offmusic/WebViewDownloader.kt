package com.offmusic.offmusic

import android.annotation.SuppressLint
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream

/**
 * Downloads a YouTube audio stream using an Android WebView (Chromium) instead of OkHttp.
 *
 * YouTube CDN allows Chromium WebView HTTP requests to serve the full audio file without
 * the ~1 MB restriction that applies to OkHttp / native Java HTTP clients. The download
 * uses the browser's fetch() API with https://www.youtube.com as the page origin, which
 * satisfies the CDN's CORS policy (Access-Control-Allow-Origin: *).
 *
 * Usage: must be created and [download] called on the main thread.
 * [cancel] may be called from any thread.
 */
@SuppressLint("SetJavaScriptEnabled")
class WebViewDownloader(private val context: Context) {

    private var webView: WebView? = null
    @Volatile private var cancelled = false
    private val mainHandler = Handler(Looper.getMainLooper())

    fun download(
        cdnUrl: String,
        destFile: File,
        onDone: () -> Unit,
        onError: (String) -> Unit,
    ) {
        check(Looper.myLooper() == Looper.getMainLooper()) { "must be called on main thread" }
        cancelled = false

        val wv = WebView(context).also { webView = it }
        wv.settings.javaScriptEnabled = true
        wv.webViewClient = WebViewClient() // prevent external browser launch

        var out: FileOutputStream? = null

        wv.addJavascriptInterface(object : Any() {
            @JavascriptInterface
            fun onChunk(b64: String) {
                if (cancelled) return
                try {
                    if (out == null) {
                        destFile.parentFile?.mkdirs()
                        out = FileOutputStream(destFile)
                    }
                    out!!.write(Base64.decode(b64, Base64.DEFAULT))
                } catch (e: Exception) {
                    AppLogger.e("WebViewDL", "write error: ${e.message}")
                }
            }

            @JavascriptInterface
            fun onComplete(bytes: Long) {
                try { out?.close() } catch (_: Exception) {}
                AppLogger.i("WebViewDL", "done — $bytes bytes → ${destFile.name}")
                mainHandler.post {
                    if (!cancelled) onDone()
                    cleanup()
                }
            }

            @JavascriptInterface
            fun onError(msg: String) {
                try { out?.close() } catch (_: Exception) {}
                destFile.delete()
                AppLogger.w("WebViewDL", "error: $msg")
                mainHandler.post {
                    if (!cancelled) onError(msg)
                    cleanup()
                }
            }
        }, "NativeBridge")

        // JSONObject.quote() produces a JSON-safe, properly escaped JS string literal.
        val urlLiteral = JSONObject.quote(cdnUrl)

        val html = """<!DOCTYPE html><html><body><script>
(async () => {
  try {
    const r = await fetch($urlLiteral, {cache:"no-store"});
    if (!r.ok) { NativeBridge.onError("HTTP " + r.status); return; }
    const reader = r.body.getReader();
    let total = 0;
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      // Convert Uint8Array → binary string → base64 in one pass
      let s = "";
      for (let i = 0; i < value.length; i++) s += String.fromCharCode(value[i]);
      NativeBridge.onChunk(btoa(s));
      total += value.length;
    }
    NativeBridge.onComplete(total);
  } catch(e) { NativeBridge.onError("" + e); }
})();
</script></body></html>"""

        // Load with youtube.com as the page origin so the CDN's CORS policy is satisfied.
        wv.loadDataWithBaseURL("https://www.youtube.com", html, "text/html", "UTF-8", null)
    }

    fun cancel() {
        cancelled = true
        mainHandler.post { cleanup() }
    }

    private fun cleanup() {
        webView?.destroy()
        webView = null
    }
}
