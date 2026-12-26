import 'dart:async';
import 'dart:math';

import 'package:flutter/gestures.dart';

import 'package:material_ui/material_ui.dart';

/// How far the open photo or video is zoomed in, and which part is shown.
class ZoomController extends TransformationController {
  static const max = 6.0;

  /// The size of the area that shows the file, known once it is laid out.
  Size _size = Size.zero;

  double get scale => value.getMaxScaleOnAxis();

  /// Zooms to [scale], keeping what is under [at] where it is. [at] is the
  /// middle of the area if not given. Does nothing before there is an area, as
  /// while a video still loads.
  void zoomTo(double scale, [Offset? at]) {
    if (_size.isEmpty) return;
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

  /// Takes in the size of the area. A zoomed file may have to move then, so
  /// that no empty strip shows beside it.
  void _resize(Size size) {
    if (size == _size) return;
    _size = size;
    // Not during the layout that tells the size.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scale > 1) zoomTo(scale);
    });
  }
}

/// Lets the mouse wheel or a pinch zoom [child] and a drag move it, with
/// buttons in the corner.
class ZoomArea extends StatefulWidget {
  const ZoomArea({
    super.key,
    required this.zoom,
    required this.child,
    this.onClick,
    this.doubleClick = false,
  });

  final ZoomController zoom;
  final Widget child;

  /// Called for a click on [child].
  final VoidCallback? onClick;

  /// Whether a double click zooms in and out again.
  final bool doubleClick;

  @override
  State<ZoomArea> createState() => _ZoomAreaState();
}

class _ZoomAreaState extends State<ZoomArea> {
  /// How far the pointer may move and still have clicked. A mouse often moves a
  /// little, and the gesture detectors would take that for a drag.
  static const _drift = kTouchSlop;

  /// Where the button went down, while it may still be a click.
  Offset? _down;

  /// Runs while a second click would make a double click.
  Timer? _second;
  Offset _first = Offset.zero;

  @override
  void dispose() {
    _second?.cancel();
    super.dispose();
  }

  void _pressed(PointerDownEvent event) {
    // A second finger makes it a pinch.
    _down = _down == null && event.buttons == kPrimaryButton
        ? event.localPosition
        : null;
  }

  void _moved(PointerMoveEvent event) {
    if (_down case final down?
        when (event.localPosition - down).distance > _drift) {
      _down = null;
    }
  }

  void _released(PointerUpEvent event) {
    if (_down == null) return;
    _down = null;
    widget.onClick?.call();
    if (!widget.doubleClick) return;
    final at = event.localPosition;
    if ((_second?.isActive ?? false) &&
        (at - _first).distance <= kDoubleTapSlop) {
      _second!.cancel();
      final zoom = widget.zoom;
      zoom.scale > 1 ? zoom.reset() : zoom.zoomTo(2.5, at);
    } else {
      _second?.cancel();
      _second = Timer(kDoubleTapTimeout, () {});
      _first = at;
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      widget.zoom._resize(constraints.biggest);
      return Stack(
        fit: StackFit.expand,
        children: [
          Listener(
            onPointerDown: _pressed,
            onPointerMove: _moved,
            onPointerUp: _released,
            onPointerCancel: (_) => _down = null,
            child: ClipRect(
              child: InteractiveViewer(
                transformationController: widget.zoom,
                maxScale: ZoomController.max,
                minScale: 1,
                // Next to no gliding on after a drag or a pinch, which would
                // undo a press of the buttons.
                interactionEndFrictionCoefficient: 1e-12,
                child: SizedBox.expand(child: widget.child),
              ),
            ),
          ),
          Positioned(
            right: 8,
            bottom: 8,
            // Without focus, so that Space stays with the video.
            child: ExcludeFocus(child: _ZoomButtons(widget.zoom)),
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
