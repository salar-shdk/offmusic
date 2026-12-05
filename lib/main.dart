import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'services/desktop_integration.dart';
import 'services/database_service.dart';
import 'app.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
    JustAudioMediaKit.ensureInitialized(linux: true, windows: true);
  }
  if (DesktopIntegration.supported) {
    await windowManager.ensureInitialized();
    // Native title bar is replaced by DesktopTitleBar (adds a widget-mode button).
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        titleBarStyle: TitleBarStyle.hidden,
        minimumSize: Size(400, 400),
      ),
      () async => windowManager.show(),
    );
  }
  await DatabaseService.init();
  runApp(const OffMusicApp());
}
