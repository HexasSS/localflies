import 'dart:async';
import 'dart:io';

import 'models.dart';
import 'pc_client.dart';

bool isConnectionError(Object error) =>
    error is ConnectionLostException ||
    error is TimeoutException ||
    (error is IOException && error is! FileSystemException);

class CopyCancelled implements Exception {}

/// Repeats requests while the connection is the problem.
class ConnectionRetry {
  ConnectionRetry({
    required this.client,
    this.reconnect,
    this.delay = const Duration(seconds: 1),
  });

  /// Tries in a row without moving any data before giving up.
  static const _attempts = 5;

  /// The current connection. It changes when the phone gets a new address, and
  /// is null once the phone was forgotten.
  final PcClient? Function() client;

  /// Looks for the phone again before another try.
  final Future<void> Function()? reconnect;
  final Duration delay;

  /// Raise this as data moves. Any progress resets the count, so a long file
  /// survives any number of drops.
  int bytesMoved = 0;
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;
  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  void checkCancelled() {
    if (isCancelled) throw CopyCancelled();
  }

  Future<T> run<T>(Future<T> Function(PcClient) work) async {
    for (var attempt = 1; ; attempt++) {
      checkCancelled();
      final before = bytesMoved;
      try {
        final current = client();
        if (current == null) throw CopyCancelled();
        return await work(current);
      } catch (error) {
        if (!isConnectionError(error)) rethrow;
        if (bytesMoved > before) attempt = 1;
        if (attempt >= _attempts) {
          throw const ConnectionLostException(
            'The connection to the phone was lost. Copy the same files again '
            'to continue where it stopped.',
          );
        }
      }
      checkCancelled();
      await Future<void>.delayed(delay * attempt);
      await reconnect?.call();
    }
  }
}
