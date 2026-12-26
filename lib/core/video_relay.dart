import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'connection_retry.dart';
import 'models.dart';
import 'identity.dart';
import 'pc_client.dart';

/// Opens the phone file from [offset], as [PcClient.openFile] does.
typedef OpenPhoneFile = Future<HttpClientResponse> Function(
  int offset,
  String? etag,
);

/// Lets a video player on this computer read one file on the phone. A player
/// cannot check the phone's certificate or be trusted with the key, so it talks
/// to this relay instead, and the relay asks the phone.
///
/// The relay only listens on this computer and only answers at [url], which
/// holds a secret. Nothing is stored: each request of the player fetches just
/// the part it asks for.
class VideoRelay {
  VideoRelay._(this._server, this._open, this._size, this._etag);

  /// Asks the phone for the file first, so that a failure shows here.
  static Future<VideoRelay> start(OpenPhoneFile open) async {
    final first = await open(0, null);
    final size = first.contentLength;
    final etag = first.headers.value(HttpHeaders.etagHeader);
    await _discard(first);
    if (size < 0 || etag == null) {
      throw const FriendlyException('The phone could not send this video.');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final relay = VideoRelay._(server, open, size, etag);
    server.listen(relay._handle, onError: (Object _) {});
    return relay;
  }

  /// Tries in a row without receiving anything before giving up.
  static const _attempts = 3;

  final HttpServer _server;
  final OpenPhoneFile _open;
  final int _size;
  final String _etag;
  final _secret = randomToken();
  final _players = <Socket>{};
  bool _closed = false;

  /// The address to give the player.
  Uri get url => Uri(
    scheme: 'http',
    host: _server.address.address,
    port: _server.port,
    path: '/$_secret',
  );

  Future<void> close() async {
    _closed = true;
    for (final player in _players.toList()) {
      player.destroy();
    }
    _players.clear();
    await _server.close(force: true);
  }

  static Future<void> _discard(HttpClientResponse response) =>
      response.listen(null).cancel();

  Future<void> _handle(HttpRequest request) async {
    try {
      final response = request.response;
      final isHead = request.method == 'HEAD';
      if (request.uri.path != '/$_secret' ||
          (request.method != 'GET' && !isHead)) {
        response.statusCode = HttpStatus.notFound;
        return await response.close();
      }

      var start = 0;
      var end = _size - 1;
      final range = RegExp(r'^bytes=(\d*)-(\d*)$')
          .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
      final from = int.tryParse(range?[1] ?? '');
      final to = int.tryParse(range?[2] ?? '');
      if (from != null || to != null) {
        if (from == null) {
          // The last so many bytes.
          start = max(0, _size - to!);
        } else {
          start = from;
          if (to != null) end = min(to, end);
        }
        if (start > end) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */$_size',
          );
          return await response.close();
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$_size',
        );
      }
      response.headers
        ..contentType = ContentType.binary
        ..set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.contentLength = end - start + 1;
      response.persistentConnection = false;

      // Writing to the socket itself, because a response silently drops what it
      // is given after the player went away, and would read the whole file.
      final player = await response.detachSocket();
      if (_closed) return player.destroy();
      _players.add(player);
      void leave() {
        _players.remove(player);
        player.destroy();
      }

      player.listen(null, onDone: leave, onError: (Object _) => leave());
      player.done.then((_) {}, onError: (Object _) => leave());
      try {
        if (!isHead) await player.addStream(_read(start, end));
        await player.flush();
      } finally {
        leave();
      }
    } catch (_) {
      // The player or the phone went away. The player sees a short reply.
    }
  }

  /// The bytes from [start] to [end], asked for again after a lost connection.
  Stream<List<int>> _read(int start, int end) async* {
    var position = start;
    var failures = 0;
    while (position <= end && !_closed) {
      try {
        final response = await _open(position, _etag);
        final expected = position == 0
            ? HttpStatus.ok
            : HttpStatus.partialContent;
        if (response.statusCode != expected ||
            response.headers.value(HttpHeaders.etagHeader) != _etag) {
          await _discard(response);
          throw const FriendlyException('The video changed on the phone.');
        }
        // Leaving this loop early also closes the connection to the phone.
        await for (final chunk in response.timeout(bodyTimeout)) {
          final take = min(chunk.length, end + 1 - position);
          yield take == chunk.length ? chunk : chunk.sublist(0, take);
          position += take;
          failures = 0;
          if (position > end) break;
        }
        if (position <= end) {
          throw const ConnectionLostException('The phone stopped sending.');
        }
      } catch (error) {
        if (!isConnectionError(error) || ++failures >= _attempts) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 500 * failures));
      }
    }
  }
}
