import 'package:flutter/material.dart';
import 'layout.dart';

/// Wraps a horizontal scrollable so it is usable with a mouse: on wide
/// screens it overlays left/right arrow buttons (shown only when there is
/// more to scroll in that direction). Dragging with the mouse also works
/// (see the scroll behavior in app.dart).
///
/// [builder] must give the supplied controller to the scrollable.
class ScrollRow extends StatefulWidget {
  final Widget Function(ScrollController controller) builder;
  const ScrollRow({super.key, required this.builder});

  @override
  State<ScrollRow> createState() => _ScrollRowState();
}

class _ScrollRowState extends State<ScrollRow> {
  final _controller = ScrollController();

  @override
  void initState() {
    super.initState();
    _controller.addListener(_update);
    // Extents are only known after the first layout.
    WidgetsBinding.instance.addPostFrameCallback((_) => _update());
  }

  @override
  void dispose() {
    _controller.removeListener(_update);
    _controller.dispose();
    super.dispose();
  }

  void _update() {
    if (mounted && useDesktopLayout(context)) setState(() {});
  }

  bool get _canLeft => _controller.hasClients && _controller.offset > 1;
  bool get _canRight =>
      _controller.hasClients &&
      _controller.position.hasContentDimensions &&
      _controller.offset < _controller.position.maxScrollExtent - 1;

  void _scrollBy(double dx) {
    final p = _controller.position;
    _controller.animateTo(
      (_controller.offset + dx).clamp(0.0, p.maxScrollExtent),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = useDesktopLayout(context);
    // Mobile: plain pass-through, identical to the unwrapped list.
    if (!wide) return widget.builder(_controller);
    return Stack(
      children: [
        widget.builder(_controller),
        if (wide && _canLeft)
          _arrow(Alignment.centerLeft, Icons.chevron_left_rounded,
              () => _scrollBy(-_controller.position.viewportDimension * 0.8)),
        if (wide && _canRight)
          _arrow(Alignment.centerRight, Icons.chevron_right_rounded,
              () => _scrollBy(_controller.position.viewportDimension * 0.8)),
      ],
    );
  }

  Widget _arrow(Alignment align, IconData icon, VoidCallback onTap) {
    return Positioned.fill(
      child: Align(
        alignment: align,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Material(
            color: Colors.black.withValues(alpha: 0.65),
            shape: const CircleBorder(),
            elevation: 2,
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(icon, size: 26, color: Colors.white),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
