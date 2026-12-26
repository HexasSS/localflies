import 'dart:async';
import 'dart:isolate';

import 'storage_scan.dart';

/// Work that takes long, in an isolate of its own. One run at a time. [P] is
/// what the work sends to say how far it is, [R] what it ends with.
class BackgroundJob<P extends Object, R extends Object> {
  BackgroundJob({required this.onProgress, required this.onResult});

  final void Function(P) onProgress;
  final void Function(R) onResult;

  ScanState state = ScanState.none;

  /// When the last complete run ended.
  DateTime? finished;

  /// Completes when the run that goes on now ends, with whether it is complete.
  Future<bool> get ended => _ended.future;
  var _ended = Completer<bool>();

  Isolate? _isolate;
  ReceivePort? _port;
  int _run = 0;

  Future<void> start<A>(void Function((SendPort, A)) work, A argument) async {
    if (state == ScanState.running) return;
    final run = ++_run;
    state = ScanState.running;
    _ended = Completer();
    final port = _port = ReceivePort();
    port.listen((message) {
      if (run != _run) return;
      switch (message) {
        case final P progress:
          onProgress(progress);
        case final R result:
          onResult(result);
          finished = DateTime.now();
          _end(ScanState.done, isComplete: true);
        default:
          // An uncaught error, or the end of an isolate that sent no result.
          _end(ScanState.failed);
      }
    });
    try {
      final isolate = await Isolate.spawn(
        work,
        (port.sendPort, argument),
        onError: port.sendPort,
        onExit: port.sendPort,
      );
      if (run == _run && state == ScanState.running) {
        _isolate = isolate;
      } else {
        isolate.kill(priority: Isolate.immediate);
      }
    } catch (_) {
      if (run == _run) _end(ScanState.failed);
    }
  }

  /// Stops a run. What an earlier one found stays.
  void cancel() {
    if (state != ScanState.running) return;
    _end(finished == null ? ScanState.none : ScanState.done);
  }

  void _end(ScanState next, {bool isComplete = false}) {
    _run++;
    state = next;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _port?.close();
    _port = null;
    _ended.complete(isComplete);
  }
}
