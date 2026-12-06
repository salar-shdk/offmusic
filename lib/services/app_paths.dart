import 'dart:io';
import 'package:path_provider/path_provider.dart';

/// Where offmusic keeps its library database and caches.
///
/// On Linux this is ~/.offmusic. path_provider's documents directory falls
/// back to $HOME when there is no ~/Documents, which spread the Hive files and
/// cache folders across the home folder.
class AppPaths {
  static late final Directory dataDir;

  /// Previous Linux location, set only when files were moved out of it, so the
  /// database can rewrite the absolute cache paths it stored.
  static String? migratedFrom;

  static final _movedEntries = [
    'audio_cache',
    'lyrics_cache',
    for (final box in [
      'songs',
      'albums',
      'artists',
      'playlists',
      'play_counts',
      'last_played',
      'meta',
    ]) ...['$box.hive', '$box.lock'],
  ];

  static Future<void> init() async {
    if (!Platform.isLinux) {
      dataDir = await getApplicationDocumentsDirectory();
      return;
    }
    dataDir = Directory('${Platform.environment['HOME']}/.offmusic');
    if (dataDir.existsSync()) return;
    dataDir.createSync(recursive: true);

    final oldDir = (await getApplicationDocumentsDirectory()).path;
    var moved = false;
    for (final name in _movedEntries) {
      final old = '$oldDir/$name';
      final type = FileSystemEntity.typeSync(old);
      if (type == FileSystemEntityType.notFound) continue;
      final target = '${dataDir.path}/$name';
      if (type == FileSystemEntityType.directory) {
        await Directory(old).rename(target);
      } else {
        await File(old).rename(target);
      }
      moved = true;
    }
    if (moved) migratedFrom = oldDir;
  }
}
