import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Thin wrapper around the native [AppLogger] (Kotlin).
///
/// All writes are fire-and-forget MethodChannel calls — callers are never
/// blocked.  The log file lives in the app's private files directory on the
/// Android side; use [getLogFilePath] to get the path for sharing.
///
/// Usage:
///   AppLog.i('AudioService', 'playing ${song.title}');
///   AppLog.e('AudioService', 'stream failed', error: e);
class AppLog {
  static const _channel = MethodChannel('com.offmusic.offmusic/log');

  // ── Log helpers ───────────────────────────────────────────────────────────

  static void d(String tag, String msg) => _write('D', tag, msg);
  static void i(String tag, String msg) => _write('I', tag, msg);
  static void w(String tag, String msg) => _write('W', tag, msg);
  static void e(String tag, String msg, {Object? error}) =>
      _write('E', tag, error != null ? '$msg | $error' : msg);

  // ── File access ───────────────────────────────────────────────────────────

  /// Returns the absolute path to the log file, or null if unavailable.
  static Future<String?> getLogFilePath() async {
    try {
      return await _channel.invokeMethod<String>('getFilePath');
    } catch (_) {
      return null;
    }
  }

  /// Clears the log file.
  static Future<void> clear() async {
    try {
      await _channel.invokeMethod('clear');
    } catch (_) {}
  }

  // ── Internal ──────────────────────────────────────────────────────────────

  static void _write(String level, String tag, String msg) {
    // Mirror to Flutter console for IDE viewing.
    debugPrint('[$level/$tag] $msg');
    // Fire-and-forget to native — never awaited.
    _channel
        .invokeMethod('write', {'level': level, 'tag': tag, 'msg': msg})
        .catchError((_) {});
  }
}
