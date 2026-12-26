import 'dart:io';

import 'connection_retry.dart';
import 'models.dart';

/// Reads one file from the phone in order, continuing after a dropped
/// connection. [onData] gets every byte exactly once.
///
/// Throws if the file is no longer the one in [entry], so the receiver never
/// gets a mix of two versions. It must treat an error as an incomplete file.
Future<void> readFile(
  RemoteEntry entry,
  ConnectionRetry connection,
  void Function(List<int>) onData,
) async {
  var offset = 0;
  await connection.run((client) async {
    if (offset == entry.size && offset > 0) return;
    await client.transfer.read(
      entry,
      offset: offset,
      stop: connection.whenCancelled,
      onData: (piece) {
        connection.checkCancelled();
        onData(piece);
        offset += piece.length;
        connection.bytesMoved += piece.length;
      },
    );
    if (offset != entry.size) throw const SocketException('Cut short');
  });
}
