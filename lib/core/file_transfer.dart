import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'client_isolate.dart';
import 'models.dart';
import 'pc_client.dart';
import 'phone_changes.dart';

/// Gets how much was moved since the last call, and how much of the file is
/// there now.
typedef OnMoved = void Function(int bytes, int position);

/// Moves the content of files in an isolate of its own. Which files, under
/// what names and what to do about problems is up to the caller. All of it
/// throws [CopyCancelled] when `stop` completes first, and no file is open any
/// more once it answers.
class FileTransfer {
  FileTransfer(PairedPhone phone) : _isolate = ClientIsolate(phone);

  final ClientIsolate _isolate;

  void close() => _isolate.close();

  /// Adds the rest of a phone file to [part], from [offset] on, or starts [part]
  /// again if the file no longer is the version [etag]. Returns the version
  /// that [part] holds now.
  Future<String?> download(
    String path,
    File part, {
    required int offset,
    required String etag,
    OnMoved? onMoved,
    Future<void>? stop,
  }) => _isolate.run(
    _download(path, part.path, offset, etag),
    onMessage: _progress(onMoved),
    stop: stop,
  );

  /// Sends the rest of [file] and returns its path on the phone.
  Future<String> upload(
    File file,
    UploadTarget target, {
    required int offset,
    required Clash clash,
    OnMoved? onMoved,
    Future<void>? stop,
  }) => _isolate.run(
    _upload(file.path, target, offset, clash),
    onMessage: _progress(onMoved),
    stop: stop,
  );

  /// Reads the rest of [entry] in order. Fails if the phone has another version
  /// of it. It waits for [onData] to handle one piece before the next, and ends
  /// when that throws.
  Future<void> read(
    RemoteEntry entry, {
    required int offset,
    required void Function(Uint8List) onData,
    Future<void>? stop,
  }) => _isolate.run(
    _read(entry.path, '"${entry.version}"', offset),
    onMessage: (message) => onData(message as Uint8List),
    stop: stop,
  );

  static void Function(Object) _progress(OnMoved? onMoved) => (message) {
    final (bytes, position) = message as (int, int);
    onMoved?.call(bytes, position);
  };

  // The functions below only pass on plain values, which can be sent.

  static ClientWork<String?> _download(
    String path,
    String partPath,
    int wantedOffset,
    String wantedEtag,
  ) => (client, link) async {
    final response = await client.openFile(
      path,
      offset: wantedOffset,
      etag: wantedEtag,
    );
    final offset = response.statusCode == HttpStatus.partialContent
        ? wantedOffset
        : 0;
    final total = offset + response.contentLength;
    final meter = _Meter(link, offset);
    final file = await File(partPath)
        .open(mode: offset > 0 ? FileMode.append : FileMode.write);
    try {
      await for (final chunk in response.timeout(bodyTimeout)) {
        link.checkStopped();
        await file.writeFrom(chunk);
        meter.add(chunk.length);
      }
      await file.flush();
    } finally {
      await file.close();
      meter.report();
    }
    if (meter.position != total) {
      throw const SocketException('Copy was cut short');
    }
    return response.headers.value(HttpHeaders.etagHeader);
  };

  static ClientWork<String> _upload(
    String path,
    UploadTarget target,
    int offset,
    Clash clash,
  ) => (client, link) async {
    final meter = _Meter(link, offset);
    try {
      return await client.upload(
        target,
        offset,
        clash,
        _content(File(path), target, meter, link),
      );
    } finally {
      meter.report();
    }
  };

  /// The rest of a file. Fails before the last piece if the file is no longer
  /// the one that was announced, so the phone never completes a mixed file.
  static Stream<List<int>> _content(
    File file,
    UploadTarget target,
    _Meter meter,
    WorkLink link,
  ) async* {
    const changed = FriendlyException(
      'The file changed while it was being copied. Copy it again.',
    );
    Future<void> check() async {
      final now = await file.stat();
      if (now.size != target.size || now.modified != target.modified) {
        throw changed;
      }
    }

    await check();
    await for (final chunk in file.openRead(meter.position, target.size)) {
      link.checkStopped();
      if (meter.position + chunk.length >= target.size) await check();
      yield chunk;
      meter.add(chunk.length);
    }
    if (meter.position != target.size) throw changed;
  }

  static ClientWork<void> _read(String path, String etag, int offset) =>
      (client, link) async {
        const pieceSize = 1 << 18;
        final response = await client.openFile(
          path,
          offset: offset,
          etag: etag,
        );
        final continues = response.statusCode == HttpStatus.partialContent;
        if (response.headers.value(HttpHeaders.etagHeader) != etag ||
            continues != offset > 0) {
          // Gives the connection back. Only a few can be open at once.
          await response.listen(null, onError: (_) {}).cancel();
          throw const FriendlyException(
            'The file changed on the phone. Refresh and try again.',
          );
        }
        final piece = BytesBuilder();
        var handled = Future<void>.value();
        // One piece may be on its way while the next one is collected.
        Future<void> sendPiece() async {
          await handled;
          link.checkStopped();
          handled = link.send(piece.takeBytes());
        }

        try {
          await for (final chunk in response.timeout(bodyTimeout)) {
            link.checkStopped();
            piece.add(chunk);
            if (piece.length >= pieceSize) await sendPiece();
          }
        } finally {
          // What arrived before a lost connection need not be sent again.
          if (piece.isNotEmpty) await sendPiece();
          await handled;
        }
      };
}

/// Counts what was moved and reports it now and then. Drawing the window for
/// each of thousands of small pieces would slow the copy down.
class _Meter {
  _Meter(this._link, this.position);

  static const _bytes = 1 << 20;
  static const _pause = Duration(milliseconds: 100);

  final WorkLink _link;
  int position;
  int _unreported = 0;
  final _sinceReport = Stopwatch()..start();

  void add(int bytes) {
    position += bytes;
    _unreported += bytes;
    if (_unreported >= _bytes || _sinceReport.elapsed >= _pause) report();
  }

  void report() {
    unawaited(_link.send((_unreported, position)));
    _unreported = 0;
    _sinceReport.reset();
  }
}
