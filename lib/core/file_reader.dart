import 'dart:io';

import 'connection_retry.dart';
import 'models.dart';
import 'pc_client.dart';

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
  final version = '"${entry.version}"';
  var offset = 0;
  await connection.run((client) async {
    if (offset == entry.size && offset > 0) return;
    final response = await client.openFile(
      entry.path,
      offset: offset,
      etag: version,
    );
    final continues = response.statusCode == HttpStatus.partialContent;
    if (response.headers.value(HttpHeaders.etagHeader) != version ||
        continues != offset > 0) {
      // Gives the connection back. Only a few can be open at once.
      await response.listen(null, onError: (_) {}).cancel();
      throw const FriendlyException(
        'The file changed on the phone. Refresh and try again.',
      );
    }
    await for (final chunk in response.timeout(bodyTimeout)) {
      connection.checkCancelled();
      onData(chunk);
      offset += chunk.length;
      connection.bytesMoved += chunk.length;
    }
    if (offset != entry.size) throw const SocketException('Cut short');
  });
}
