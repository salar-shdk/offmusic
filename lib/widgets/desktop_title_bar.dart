import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import '../services/desktop_integration.dart';

/// Custom window title bar for desktop (the native one is hidden): drag area,
/// a button that switches to the mini widget, and minimize / maximize / close.
class DesktopTitleBar extends StatefulWidget {
  final DesktopIntegration desktop;
  const DesktopTitleBar({super.key, required this.desktop});

  @override
  State<DesktopTitleBar> createState() => _DesktopTitleBarState();
}

class _DesktopTitleBarState extends State<DesktopTitleBar> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    windowManager.isMaximized().then((v) {
      if (mounted) setState(() => _maximized = v);
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  Future<void> _toggleMaximize() async {
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget btn(IconData icon, String tip, VoidCallback onTap, {Color? hover}) =>
        Tooltip(
          message: tip,
          child: InkWell(
            onTap: onTap,
            hoverColor: hover ?? Colors.white12,
            child: SizedBox(
              width: 46,
              height: 36,
              child: Icon(icon, size: 16, color: Colors.white70),
            ),
          ),
        );

    // macOS keeps its native traffic-light buttons at the top-left, so leave
    // room for them and skip the custom minimize / maximize / close.
    final isMac = Platform.isMacOS;

    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SizedBox(
        height: 36,
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onDoubleTap: _toggleMaximize,
                onPanStart: (_) => windowManager.startDragging(),
                child: _Drag(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: EdgeInsets.only(left: isMac ? 80 : 14),
                      child: const Text(
                        'offmusic',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Colors.white54,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            btn(
              Icons.picture_in_picture_alt_rounded,
              'Widget mode',
              widget.desktop.enterMini,
            ),
            if (!isMac) ...[
              btn(Icons.remove_rounded, 'Minimize', windowManager.minimize),
              btn(
                _maximized
                    ? Icons.filter_none_rounded
                    : Icons.crop_square_rounded,
                _maximized ? 'Restore' : 'Maximize',
                _toggleMaximize,
              ),
              btn(
                Icons.close_rounded,
                'Close',
                windowManager.close,
                hover: Colors.red,
              ),
            ] else
              const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

class _Drag extends StatelessWidget {
  final Widget child;
  const _Drag({required this.child});
  @override
  Widget build(BuildContext context) => child;
}
