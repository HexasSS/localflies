import 'dart:async';
import 'dart:io';
import 'dart:isolate';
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

/// A [VideoRelay] in an isolate of its own. A video is far more data than
/// anything else the app shows, and on Windows the isolate of the window also
/// has to answer Windows: when it is busy moving a video, the window stops
/// responding.
class BackgroundVideoRelay {
  BackgroundVideoRelay._(this.url, this._commands, this._ended);

  /// [relocate] looks for the phone again after a lost connection, and gives
  /// its address now, or null when it was not found.
  static Future<BackgroundVideoRelay> start(
    PairedPhone phone,
    String path, {
    required Future<PairedPhone?> Function() relocate,
  }) async {
    final messages = ReceivePort();
    final started = Completer<(Uri, SendPort)>();
    final ended = Completer<void>();
    messages.listen((message) async {
      switch (message) {
        case (final Uri url, final SendPort commands):
          started.complete((url, commands));
        case final SendPort answer:
          PairedPhone? found;
          try {
            found = await relocate();
          } catch (_) {
            // Not found, then.
          }
          answer.send(found);
        default:
          // Why it could not start, or null at the end of the isolate.
          if (!started.isCompleted) {
            started.completeError(
              message is Exception
                  ? message
                  : const FriendlyException('The video could not be opened.'),
            );
          }
          if (message == null) {
            messages.close();
            ended.complete();
          }
      }
    });
    try {
      await Isolate.spawn(
        _relayInIsolate,
        (messages.sendPort, phone, path),
        onExit: messages.sendPort,
        // A stray error of one connection must not end the video.
        errorsAreFatal: false,
      );
    } catch (_) {
      messages.close();
      rethrow;
    }
    final (url, commands) = await started.future;
    return BackgroundVideoRelay._(url, commands, ended.future);
  }

  /// The address to give the player.
  final Uri url;
  final SendPort _commands;
  final Future<void> _ended;

  Future<void> close() {
    _commands.send(null);
    return _ended;
  }
}

Future<void> _relayInIsolate((SendPort, PairedPhone, String) job) async {
  final (messages, phone, path) = job;
  var client = PcClient(phone);

  Future<HttpClientResponse> open(int offset, String? etag) async {
    final used = client;
    try {
      return await used.openFile(path, offset: offset, etag: etag);
    } on Exception catch (error) {
      if (!isConnectionError(error)) rethrow;
      // Another request of the player may have found the phone already.
      if (identical(used, client)) {
        final answer = ReceivePort();
        messages.send(answer.sendPort);
        final found = await answer.first as PairedPhone?;
        if (found == null) rethrow;
        if (identical(used, client) &&
            (found.host != used.phone.host || found.port != used.phone.port)) {
          client = PcClient(found);
          used.close();
        }
      }
      return client.openFile(path, offset: offset, etag: etag);
    }
  }

  final VideoRelay relay;
  try {
    relay = await VideoRelay.start(open);
  } catch (error) {
    client.close();
    // Not every error can be sent to another isolate.
    messages.send(switch (error) {
      FriendlyException() => error,
      _ when isConnectionError(error) => TimeoutException('No answer'),
      _ => const FriendlyException('The video could not be opened.'),
    });
    return;
  }
  final commands = ReceivePort();
  messages.send((relay.url, commands.sendPort));
  await commands.first;
  await relay.close();
  client.close();
}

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
    if (size < 0 || etag == null) {
      await _discard(first);
      throw const FriendlyException('The phone could not send this video.');
    }
    if (!isVideoData(await _beginning(first))) {
      throw const FriendlyException('This file is not a video.');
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

  /// Whether a file begins like a video. The name says nothing: a playlist
  /// can be called `clip.mp4`, and the player would then contact the addresses
  /// in it.
  static bool isVideoData(List<int> start) {
    bool has(int at, List<int> bytes) =>
        start.length >= at + bytes.length &&
        [for (var i = 0; i < bytes.length; i++) start[at + i] == bytes[i]]
            .every((same) => same);
    bool says(int at, String text) => has(at, text.codeUnits);
    return const ['ftyp', 'moov', 'mdat', 'free', 'skip', 'wide', 'pnot']
            .any((type) => says(4, type)) || // MP4, MOV and 3GP
        has(0, const [0x1a, 0x45, 0xdf, 0xa3]) || // MKV and WebM
        says(0, 'RIFF') && says(8, 'AVI ') ||
        has(0, const [0x00, 0x00, 0x01, 0xba]) || // MPEG
        has(0, const [0x00, 0x00, 0x01, 0xb3]) ||
        has(0, const [0x47]) && has(188, const [0x47]) || // MPEG-TS
        has(4, const [0x47]) && has(196, const [0x47]) || // M2TS
        has(0, const [0x30, 0x26, 0xb2, 0x75]) || // WMV
        says(0, 'FLV') ||
        says(0, 'OggS');
  }

  /// The first bytes of a file. The rest is not fetched.
  static Future<List<int>> _beginning(HttpClientResponse response) async {
    final start = <int>[];
    await for (final chunk in response.timeout(bodyTimeout)) {
      start.addAll(chunk);
      if (start.length >= 256) break;
    }
    return start;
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
