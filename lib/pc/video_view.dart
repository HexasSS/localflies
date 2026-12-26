import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../core/models.dart';
import '../core/video_relay.dart';
import 'pc_state.dart';

Future<void>? _library;

/// Loads the video library away from the UI thread. It is very large, and the
/// first time Windows also scans it, which would stop the window from
/// responding. Loaded once, it is ready for the player.
Future<void> loadVideoLibrary() => _library ??= _loadVideoLibrary();

Future<void> _loadVideoLibrary() async {
  if (!Platform.isWindows) return;
  try {
    await Isolate.run(() {
      DynamicLibrary.open('libmpv-2.dll');
    });
  } catch (_) {
    // The player then loads it, and reports what is wrong.
  }
}

/// Plays a video that stays on the phone.
class VideoView extends StatefulWidget {
  const VideoView({super.key, required this.state, required this.entry});

  final PcState state;
  final RemoteEntry entry;

  @override
  State<VideoView> createState() => _VideoViewState();
}

class _VideoViewState extends State<VideoView> {
  VideoRelay? _relay;
  Player? _player;
  VideoController? _controller;
  StreamSubscription<String>? _errors;
  Timer? _failure;
  String? _error;

  /// Takes the keys, so that Space plays and pauses as soon as a video opens.
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.state.windows?.hidden.addListener(_pause);
    // Asked for, because autofocus loses to the viewer around this.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
    _start();
  }

  @override
  void dispose() {
    widget.state.windows?.hidden.removeListener(_pause);
    _stop();
    _focus.dispose();
    super.dispose();
  }

  /// The window went to the icon near the clock. Sound must not go on there.
  void _pause() => _player?.pause();

  void _stop() {
    _errors?.cancel();
    _failure?.cancel();
    _failure = null;
    final player = _player;
    final relay = _relay;
    _player = null;
    _relay = null;
    // The player first, so that it does not see its source vanish.
    Future(() async {
      await player?.dispose();
      await relay?.close();
    });
  }

  Future<void> _start() async {
    try {
      final relay = await VideoRelay.start(
        (offset, etag) => widget.state.ask(
          (client) =>
              client.openFile(widget.entry.path, offset: offset, etag: etag),
        ),
      );
      if (!mounted) return unawaited(relay.close());
      _relay = relay;
      await loadVideoLibrary();
      if (!mounted) return;
      MediaKit.ensureInitialized();
      final player = _player = Player();
      _controller = VideoController(player);
      // mpv also reports problems that do not stop the video, such as a missing
      // sound device, and can do so before it knows the length. So only a video
      // that still has none a while later counts as failed.
      _errors = player.stream.error.listen((_) {
        _failure ??= Timer(const Duration(seconds: 8), () {
          if (mounted && player.state.duration == Duration.zero) {
            setState(() => _error = 'This video cannot be played.');
          }
        });
      });
      setState(() {});
      await player.open(Media('${relay.url}'));
    } catch (problem) {
      if (mounted) setState(() => _error = explain(problem));
    }
  }

  void _retry() {
    _stop();
    setState(() {
      _controller = null;
      _error = null;
    });
    _start();
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.space): () =>
          _player?.playOrPause(),
    },
    child: Focus(focusNode: _focus, child: _content()),
  );

  Widget _content() {
    if (_error case final error?) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(error, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(onPressed: _retry, child: const Text('Try again')),
          ],
        ),
      );
    }
    final player = _player;
    final controller = _controller;
    if (player == null || controller == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Column(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: player.playOrPause,
            child: Video(controller: controller, controls: NoVideoControls),
          ),
        ),
        // The arrow keys stay with the viewer, to change the video.
        ExcludeFocus(child: _Controls(player)),
      ],
    );
  }
}

class _Controls extends StatefulWidget {
  const _Controls(this.player);

  final Player player;

  @override
  State<_Controls> createState() => _ControlsState();
}

class _ControlsState extends State<_Controls> {
  late final List<StreamSubscription<Object>> _changes;

  /// Where the person is dragging to. The video jumps there when they let go,
  /// so that dragging does not ask the phone for every position on the way.
  double? _drag;
  bool _muted = false;

  @override
  void initState() {
    super.initState();
    final stream = widget.player.stream;
    void redraw(Object _) => setState(() {});
    _changes = [
      stream.position.listen(redraw),
      stream.duration.listen(redraw),
      stream.playing.listen(redraw),
      stream.buffering.listen(redraw),
    ];
  }

  @override
  void dispose() {
    for (final change in _changes) {
      change.cancel();
    }
    super.dispose();
  }

  static String _time(Duration time) {
    String two(int value) => '$value'.padLeft(2, '0');
    final minutes = time.inMinutes % 60;
    final seconds = two(time.inSeconds % 60);
    return time.inHours > 0
        ? '${time.inHours}:${two(minutes)}:$seconds'
        : '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.player.state;
    final length = state.duration.inMilliseconds.toDouble();
    final position = (_drag ?? state.position.inMilliseconds.toDouble())
        .clamp(0, length)
        .toDouble();
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
      child: Row(
        children: [
          IconButton(
            tooltip: state.playing ? 'Pause' : 'Play',
            onPressed: widget.player.playOrPause,
            icon: Icon(state.playing ? Icons.pause : Icons.play_arrow),
          ),
          Text(_time(Duration(milliseconds: position.round()))),
          Expanded(
            child: Slider(
              value: position,
              max: length,
              onChanged: length == 0
                  ? null
                  : (value) => setState(() => _drag = value),
              onChangeEnd: (value) async {
                await widget.player.seek(Duration(milliseconds: value.round()));
                if (mounted) setState(() => _drag = null);
              },
            ),
          ),
          Text(_time(state.duration)),
          const SizedBox(width: 8),
          SizedBox.square(
            dimension: 20,
            child: state.buffering
                ? const CircularProgressIndicator(strokeWidth: 2)
                : null,
          ),
          IconButton(
            tooltip: _muted ? 'Sound on' : 'Mute',
            onPressed: () {
              setState(() => _muted = !_muted);
              widget.player.setVolume(_muted ? 0 : 100);
            },
            icon: Icon(_muted ? Icons.volume_off : Icons.volume_up),
          ),
        ],
      ),
    );
  }
}
