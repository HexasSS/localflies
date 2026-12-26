import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'connection_retry.dart';
import 'models.dart';
import 'pc_client.dart';

/// Work with a connection to the phone. It is sent to another isolate, so it
/// may only use plain values from around it. Best made in a static function.
typedef ClientWork<R> = Future<R> Function(PcClient client, WorkLink link);

/// What work in the background uses to talk to the isolate that asked for it.
class WorkLink {
  WorkLink._(this._send);

  final void Function(Object message) _send;
  final _unhandled = Queue<Completer<void>>();
  bool _isStopped = false;
  bool _isClosed = false;

  void checkStopped() {
    if (_isStopped) throw CopyCancelled();
  }

  /// Sends plain data. Completes once the other side has handled it, so waiting
  /// for that keeps data from piling up there.
  Future<void> send(Object message) {
    if (_isClosed) return Future.value();
    final handled = Completer<void>();
    _unhandled.add(handled);
    _send(message);
    return handled.future;
  }

  void _close() {
    _isClosed = true;
    for (final handled in _unhandled) {
      handled.complete();
    }
    _unhandled.clear();
  }
}

/// A second connection to the phone, in an isolate of its own. In the isolate
/// that draws the window, every piece of network data waits for the window's
/// messages, which makes large files many times slower.
class ClientIsolate {
  ClientIsolate(this._phone);

  final PairedPhone _phone;
  final _jobs = <int, _Job>{};
  Future<SendPort>? _worker;
  int _lastId = 0;
  bool _isClosed = false;

  /// Whether the isolate was started and has not ended yet.
  bool get isRunning => _worker != null;

  /// Runs [work] there. It can end early, with [CopyCancelled], when [stop]
  /// completes. [onMessage] gets what it sends, and ends it by throwing.
  Future<R> run<R>(
    ClientWork<R> work, {
    void Function(Object message)? onMessage,
    Future<void>? stop,
  }) async {
    const closed = SocketException('The connection was closed');
    // Before starting an isolate that nobody would end, and again after it.
    if (_isClosed) throw closed;
    final worker = await (_worker ??= _start());
    if (_isClosed) throw closed;
    final id = ++_lastId;
    final job = _jobs[id] = _Job(onMessage);
    worker.send(_Start(id, work));
    unawaited(
      stop?.then((_) {
        if (_jobs.containsKey(id)) worker.send(_Stop(id));
      }),
    );
    try {
      return await job.result.future as R;
    } finally {
      _jobs.remove(id);
    }
  }

  /// Ends the connection, and with it all work that still goes on.
  void close() {
    _isClosed = true;
    _worker?.then((worker) => worker.send(null)).ignore();
  }

  Future<SendPort> _start() async {
    final port = ReceivePort();
    final worker = Completer<SendPort>();
    port.listen((message) {
      switch (message) {
        case final SendPort control:
          worker.complete(control);
        case _Message(:final id, :final content):
          final job = _jobs[id];
          try {
            job?.onMessage?.call(content);
          } catch (error, stack) {
            job!.error ??= (error, stack);
            worker.future.then((worker) => worker.send(_Stop(id))).ignore();
          }
          worker.future.then((worker) => worker.send(_Handled(id))).ignore();
        case _Done(:final id, :final result):
          final job = _jobs[id];
          if (job?.error case (final error, final stack)?) {
            job!.result.completeError(error, stack);
          } else {
            job?.result.complete(result);
          }
        case _Failed(:final id, :final error, :final stack):
          final job = _jobs[id];
          final (cause, trace) = job?.error ?? (error, stack);
          job?.result.completeError(cause, trace);
        default:
          // The isolate ended.
          port.close();
          _worker = null;
          const gone = SocketException('The connection was closed');
          if (!worker.isCompleted) worker.completeError(gone);
          for (final job in _jobs.values) {
            if (!job.result.isCompleted) job.result.completeError(gone);
          }
      }
    });
    try {
      await Isolate.spawn(
        _work,
        (port.sendPort, _phone),
        onExit: port.sendPort,
        errorsAreFatal: false,
        debugName: 'copying',
      );
    } catch (_) {
      port.close();
      _worker = null;
      rethrow;
    }
    return worker.future;
  }

  static void _work((SendPort, PairedPhone) start) {
    final (port, phone) = start;
    final client = PcClient(phone);
    final links = <int, WorkLink>{};
    final control = ReceivePort();
    port.send(control.sendPort);

    Future<void> run(int id, ClientWork<Object?> work) async {
      final link = links[id] = WorkLink._(
        (message) => port.send(_Message(id, message)),
      );
      try {
        port.send(_Done(id, await work(client, link)));
      } catch (error, stack) {
        port.send(_Failed(id, _sendable(error), stack));
      } finally {
        links.remove(id);
      }
    }

    control.listen((message) {
      switch (message) {
        case _Start(:final id, :final work):
          unawaited(run(id, work));
        case _Stop(:final id):
          links[id]?._isStopped = true;
        case _Handled(:final id):
          // Empty when the work ended without waiting.
          final waiting = links[id]?._unhandled;
          if (waiting?.isNotEmpty ?? false) waiting!.removeFirst().complete();
        default:
          // Without ports and connections, the isolate ends after its work.
          control.close();
          client.close();
          for (final link in links.values) {
            link._close();
          }
      }
    });
  }

  /// Errors that callers tell apart stay as they are. Others may hold things
  /// that cannot leave their isolate.
  static Object _sendable(Object error) => switch (error) {
    FriendlyException() || FileSystemException() || CopyCancelled() => error,
    _ when isConnectionError(error) => SocketException('$error'),
    _ => StateError('$error'),
  };
}

class _Job {
  _Job(this.onMessage);

  final void Function(Object)? onMessage;
  final result = Completer<Object?>();

  /// Why [onMessage] ended it.
  (Object, StackTrace)? error;
}

class _Start {
  const _Start(this.id, this.work);
  final int id;
  final ClientWork<Object?> work;
}

class _Stop {
  const _Stop(this.id);
  final int id;
}

class _Handled {
  const _Handled(this.id);
  final int id;
}

class _Message {
  const _Message(this.id, this.content);
  final int id;
  final Object content;
}

class _Done {
  const _Done(this.id, this.result);
  final int id;
  final Object? result;
}

class _Failed {
  const _Failed(this.id, this.error, this.stack);
  final int id;
  final Object error;
  final StackTrace stack;
}
