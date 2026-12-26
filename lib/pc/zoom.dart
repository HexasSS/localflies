import 'dart:math';

import 'package:material_ui/material_ui.dart';

/// How far the open photo or video is zoomed in, and which part is shown.
class ZoomController extends TransformationController {
  static const max = 6.0;

  /// The size of the area that shows the file, known once it is laid out.
  Size _size = Size.zero;

  double get scale => value.getMaxScaleOnAxis();

  /// Zooms to [scale], keeping what is under [at] where it is. [at] is the
  /// middle of the area if not given.
  void zoomTo(double scale, [Offset? at]) {
    final next = scale.clamp(1.0, max);
    final point = at ?? _size.center(Offset.zero);
    final scene = toScene(point);
    // Never past an edge, so that no empty strip shows beside the file.
    double shift(double from, double length) =>
        from.clamp(length * (1 - next), 0.0);
    value = Matrix4.diagonal3Values(next, next, next)
      ..setTranslationRaw(
        shift(point.dx - scene.dx * next, _size.width),
        shift(point.dy - scene.dy * next, _size.height),
        0,
      );
  }

  void zoomIn() => zoomTo(scale * 1.5);

  /// Snaps to the whole file, which rounding would otherwise just miss.
  void zoomOut() {
    final next = scale / 1.5;
    zoomTo(next < 1.01 ? 1 : next);
  }

  void reset() => value = Matrix4.identity();
}

/// Lets the mouse wheel or a pinch zoom [child] and a drag move it, with
/// buttons in the corner.
class ZoomArea extends StatelessWidget {
  const ZoomArea({
    super.key,
    required this.zoom,
    required this.child,
    this.doubleClick = false,
  });

  final ZoomController zoom;
  final Widget child;

  /// Whether a double click zooms in and out again. Off where a single click
  /// does something, which would then have to wait for the second one.
  final bool doubleClick;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      zoom._size = constraints.biggest;
      Widget view = InteractiveViewer(
        transformationController: zoom,
        maxScale: ZoomController.max,
        minScale: 1,
        child: SizedBox.expand(child: child),
      );
      if (doubleClick) {
        var at = Offset.zero;
        view = GestureDetector(
          onDoubleTapDown: (details) => at = details.localPosition,
          onDoubleTap: () =>
              zoom.scale > 1 ? zoom.reset() : zoom.zoomTo(2.5, at),
          child: view,
        );
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(child: view),
          Positioned(
            right: 8,
            bottom: 8,
            // Without focus, so that Space stays with the video.
            child: ExcludeFocus(child: _ZoomButtons(zoom)),
          ),
        ],
      );
    },
  );
}

class _ZoomButtons extends StatelessWidget {
  const _ZoomButtons(this.zoom);

  final ZoomController zoom;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.8),
    borderRadius: BorderRadius.circular(20),
    child: ListenableBuilder(
      listenable: zoom,
      builder: (context, _) {
        final scale = zoom.scale;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Zoom out',
              onPressed: scale > 1 ? zoom.zoomOut : null,
              icon: const Icon(Icons.remove),
            ),
            Tooltip(
              message: 'Show all',
              child: TextButton(
                onPressed: zoom.reset,
                child: Text('${max(100, (scale * 100).round())}%'),
              ),
            ),
            IconButton(
              tooltip: 'Zoom in',
              onPressed: scale < ZoomController.max ? zoom.zoomIn : null,
              icon: const Icon(Icons.add),
            ),
          ],
        );
      },
    ),
  );
}
