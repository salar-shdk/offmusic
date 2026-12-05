import 'dart:io' show Platform;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';

/// Width at which the desktop layout kicks in.
const double kWideBreakpoint = 840;

/// True on Windows / Linux / macOS windows wide enough for the desktop
/// layout (side navigation, two-column Now Playing, ...). Phones and tablets
/// keep the original mobile layout regardless of their width.
bool useDesktopLayout(BuildContext context) =>
    !kIsWeb &&
    (Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
    MediaQuery.sizeOf(context).width >= kWideBreakpoint;
