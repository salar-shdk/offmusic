import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';
import '../providers/player_provider.dart';
import '../services/audio_service.dart' as audio show RepeatMode;
import '../services/desktop_integration.dart';
import '../theme/fonts.dart';

/// Desktop mini widget: a small frameless, always-on-top card showing the
/// current song and basic controls. Drag anywhere to move it, double-click to
/// switch between the compact / wide / square layouts.
class MiniWidget extends StatefulWidget {
  final DesktopIntegration desktop;
  const MiniWidget({super.key, required this.desktop});

  @override
  State<MiniWidget> createState() => _MiniWidgetState();
}

class _MiniWidgetState extends State<MiniWidget> {
  bool _hover = false;
  bool _dragging = false;
  double _dragValue = 0;

  // Window drag.
  // Mouse/trackpad → GestureDetector.onPanStart → windowManager.startDragging().
  // Touch/stylus   → Listener.onPointerDown → native "offmusic/touch_drag" channel.
  //   The native side captures the actual GdkDevice (touch device) + screen coords
  //   from each GDK_BUTTON_PRESS / GDK_TOUCH_BEGIN before GTK dispatches it.
  //   startDragging() always uses gdk_seat_get_pointer() (the mouse device), which
  //   has no active serial for touch events, so it silently fails on touch screens.
  //   Our channel calls gdk_window_begin_move_drag_for_device() with the correct device.
  static const _touchDragChannel = MethodChannel('offmusic/touch_drag');

  static String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final player = context.watch<PlayerProvider>();
    final desktop = widget.desktop;
    final song = player.currentSong;
    final layout = desktop.miniSize;

    final (Color bg, Color fg, Color border) = switch (desktop.style) {
      MiniStyle.dark  => (const Color(0xE6000000), Colors.white,         const Color(0x26FFFFFF)),
      MiniStyle.light => (const Color(0xF0FFFFFF), const Color(0xFF111111), const Color(0x26000000)),
      MiniStyle.glass => (const Color(0x80000000), Colors.white,         const Color(0x40FFFFFF)),
    };
    final shadows = (desktop.style == MiniStyle.glass)
        ? const [Shadow(blurRadius: 8, color: Color(0xCC000000))]
        : null;
    final dim = fg.withValues(alpha: 0.7);
    final accent = Theme.of(context).colorScheme.primary;

    final progress = player.duration.inMilliseconds == 0
        ? 0.0
        : (player.position.inMilliseconds / player.duration.inMilliseconds)
              .clamp(0.0, 1.0);

    TextStyle ts(double size, Color color, {FontWeight weight = FontWeight.w400}) =>
        TextStyle(
          fontFamily: kFontFamily,
          fontFamilyFallback: kFontFallback,
          fontSize: size,
          fontWeight: weight,
          color: color,
          shadows: shadows,
        );

    Widget iconBtn(
      IconData icon,
      VoidCallback? onTap, {
      double size = 24,
      Color? color,
      String? tip,
    }) => IconButton(
      tooltip: tip,
      onPressed: onTap,
      iconSize: size,
      color: color ?? fg,
      visualDensity: VisualDensity.compact,
      icon: Icon(icon, shadows: shadows),
    );

    Widget art(double s, double radius) => ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Container(
        width: s,
        height: s,
        color: Colors.white12,
        child: song == null
            ? Icon(Icons.music_note_rounded, color: dim)
            : CachedNetworkImage(
                imageUrl: song.thumbnailUrl,
                fit: BoxFit.cover,
                errorWidget: (_, __, ___) =>
                    Icon(Icons.music_note_rounded, color: dim),
              ),
      ),
    );

    Widget texts({
      required double titleSize,
      bool album = true,
      int lines = 2,
      CrossAxisAlignment align = CrossAxisAlignment.start,
    }) {
      final ta = align == CrossAxisAlignment.center
          ? TextAlign.center
          : TextAlign.start;
      return Column(
        crossAxisAlignment: align,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            song?.title ?? 'Nothing playing',
            maxLines: lines,
            textAlign: ta,
            overflow: TextOverflow.ellipsis,
            style: ts(titleSize, fg, weight: FontWeight.w700),
          ),
          Text(
            song?.artist ?? 'offmusic',
            maxLines: 1,
            textAlign: ta,
            overflow: TextOverflow.ellipsis,
            style: ts(titleSize - 3, dim),
          ),
          if (album && song != null && song.album.isNotEmpty)
            Text(
              song.album,
              maxLines: 1,
              textAlign: ta,
              overflow: TextOverflow.ellipsis,
              style: ts(titleSize - 5, dim),
            ),
        ],
      );
    }

    Widget progressRow() => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              activeTrackColor: fg,
              inactiveTrackColor: fg.withValues(alpha: 0.2),
              thumbColor: fg,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
              overlayShape: SliderComponentShape.noOverlay,
              trackShape: const RoundedRectSliderTrackShape(),
            ),
            child: Slider(
              value: _dragging ? _dragValue : progress,
              onChanged: (v) => setState(() {
                _dragging = true;
                _dragValue = v;
              }),
              onChangeEnd: (v) {
                setState(() => _dragging = false);
                player.seek(
                  Duration(
                    milliseconds: (v * player.duration.inMilliseconds).round(),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_fmt(player.position), style: ts(11, dim)),
                Text(_fmt(player.duration), style: ts(11, dim)),
              ],
            ),
          ),
        ],
      ),
    );

    Widget controls({bool extras = true, double main = 38}) => Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        if (extras)
          iconBtn(
            player.repeatMode == audio.RepeatMode.one
                ? Icons.repeat_one_rounded
                : Icons.repeat_rounded,
            player.cycleRepeat,
            size: 22,
            color: player.repeatMode == audio.RepeatMode.none ? dim : accent,
          ),
        iconBtn(
          Icons.skip_previous_rounded,
          player.skipPrevious,
          size: main * 0.8,
        ),
        iconBtn(
          player.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          player.togglePlay,
          size: main,
        ),
        iconBtn(Icons.skip_next_rounded, player.skipNext, size: main * 0.8),
        if (extras)
          iconBtn(
            Icons.shuffle_rounded,
            player.toggleShuffle,
            size: 22,
            color: player.shuffle ? accent : dim,
          ),
      ],
    );

    final Widget body;
    final double radius;
    switch (layout) {
      case MiniSize.compact:
        radius = 48;
        body = Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 10, 0),
          child: Row(
            children: [
              art(64, 14),
              const SizedBox(width: 14),
              Expanded(child: texts(titleSize: 16, album: false, lines: 1)),
              iconBtn(
                Icons.skip_previous_rounded,
                player.skipPrevious,
                size: 24,
              ),
              iconBtn(
                player.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
                player.togglePlay,
                size: 32,
              ),
              iconBtn(Icons.skip_next_rounded, player.skipNext, size: 24),
            ],
          ),
        );
      case MiniSize.wide:
        radius = 18;
        body = Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 4),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                children: [
                  art(96, 12),
                  const SizedBox(width: 14),
                  Expanded(child: texts(titleSize: 19)),
                ],
              ),
              progressRow(),
              controls(),
            ],
          ),
        );
      case MiniSize.square:
        radius = 28;
        body = Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: AspectRatio(aspectRatio: 1, child: art(400, 18)),
                ),
              ),
              const SizedBox(height: 10),
              texts(
                titleSize: 17,
                album: false,
                lines: 1,
                align: CrossAxisAlignment.center,
              ),
              progressRow(),
              controls(extras: false, main: 38),
            ],
          ),
        );
    }

    return Material(
      type: MaterialType.transparency,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            // For touch/stylus: call the native channel on pointer-down (before
            // slop threshold), while the GDK event serial is still fresh.
            // gdk_window_begin_move_drag_for_device() on Wayland needs the
            // serial from the active touch event; calling it later (after
            // onPanStart's slop delay) causes the compositor to reject it.
            onPointerDown: (e) {
              if (e.kind == PointerDeviceKind.touch ||
                  e.kind == PointerDeviceKind.stylus) {
                _touchDragChannel.invokeMethod<void>('startDrag');
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onDoubleTap: desktop.cycleSize,
              onPanStart: (d) {
                if (d.kind == PointerDeviceKind.touch ||
                    d.kind == PointerDeviceKind.stylus) return;
                // Mouse / trackpad: standard window_manager drag (uses
                // gdk_seat_get_pointer() which is correct for mouse).
                windowManager.startDragging();
              },
            child: Builder(
              builder: (_) => DecoratedBox(
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(radius),
                  border: Border.all(color: border, width: 0.5),
                ),
                child: Stack(
                  children: [
                    Positioned.fill(child: body),
                    // Window actions, shown on hover only so the widget stays
                    // clean. Compact keeps just the essentials.
                    Positioned(
                      top: layout == MiniSize.compact ? 2 : 6,
                      right: layout == MiniSize.compact ? 14 : 6,
                      child: AnimatedOpacity(
                        opacity: _hover ? 1 : 0,
                        duration: const Duration(milliseconds: 150),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            iconBtn(
                              Icons.palette_outlined,
                              desktop.cycleStyle,
                              size: 16,
                              tip: 'Change style',
                            ),
                            iconBtn(
                              Icons.open_in_full_rounded,
                              desktop.exitMini,
                              size: 16,
                              tip: 'Open full window',
                            ),
                            iconBtn(
                              Icons.close_rounded,
                              () => windowManager.close(),
                              size: 16,
                              tip: 'Close',
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        ),
      ),
    );
  }
}
