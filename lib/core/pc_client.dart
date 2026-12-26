import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import 'cleaning.dart';
import 'file_search.dart';
import 'file_transfer.dart';
import 'identity.dart';
import 'connection_retry.dart';
import 'duplicates.dart';
import 'models.dart';
import 'pairing.dart';
import 'phone_changes.dart';
import 'storage_scan.dart';

/// What the PC remembers about a paired phone.
class PairedPhone {
  const PairedPhone({
    required this.fingerprint,
    required this.name,
    required this.token,
    required this.host,
    required this.port,
  });

  factory PairedPhone.fromJson(Map<String, dynamic> json) => PairedPhone(
    fingerprint: json['fingerprint'] as String,
    name: json['name'] as String,
    token: json['token'] as String,
    host: json['host'] as String,
    port: json['port'] as int,
  );

  final String fingerprint;
  final String name;
  final String token;
  final String host;
  final int port;

  PairedPhone at(String host, int port) => PairedPhone(
    fingerprint: fingerprint,
    name: name,
    token: token,
    host: host,
    port: port,
  );

  Map<String, dynamic> toJson() => {
    'fingerprint': fingerprint,
    'name': name,
    'token': token,
    'host': host,
    'port': port,
  };
}

/// How long a reply may pause before the connection counts as lost.
const bodyTimeout = Duration(seconds: 20);

/// An HTTPS client that only talks to one certificate. Self-signed
/// certificates never pass normal validation, so every handshake reaches the
/// callback below and is compared with the remembered fingerprint.
class _PinnedClient {
  _PinnedClient(this.host, this.port, this.fingerprint) {
    _http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 20)
      ..maxConnectionsPerHost = 8
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (certificate, _, _) {
        final seen = sha256Hex(certificate.der);
        fingerprint ??= seen;
        _wrongPhone = fingerprint != seen;
        return !_wrongPhone;
      };
  }

  final String host;
  final int port;

  /// Null only before the first connection of a new pairing.
  String? fingerprint;
  late final HttpClient _http;
  bool _wrongPhone = false;

  Future<HttpClientResponse> send(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    Object? body,
    Stream<List<int>>? content,
    int contentLength = 0,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final uri = Uri(
      scheme: 'https',
      host: host,
      port: port,
      path: path,
      queryParameters: query.isEmpty ? null : query,
    );
    HttpClientRequest? request;
    // Why [content] stopped, if it did. Dart may report the short request
    // instead, which would look like a lost connection and be tried again.
    (Object, StackTrace)? contentError;
    try {
      request = await _http.openUrl(method, uri);
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      if (content != null) {
        request.headers.contentType = ContentType.binary;
        request.contentLength = contentLength;
        await _sendContent(
          request,
          content.handleError((Object error, StackTrace stack) {
            contentError = (error, stack);
            Error.throwWithStackTrace(error, stack);
          }),
        );
      }
      final response = await request.close().timeout(timeout);
      if (response.statusCode >= 300) {
        final text = await utf8.decodeStream(response.timeout(bodyTimeout));
        String message;
        try {
          message = (jsonDecode(text) as Map)['error'] as String;
        } catch (_) {
          message = 'The phone refused the request.';
        }
        throw FriendlyException(message, status: response.statusCode);
      }
      return response;
    } on HttpException {
      if (contentError case (final error, final stack)?) {
        Error.throwWithStackTrace(error, stack);
      }
      rethrow;
    } on HandshakeException {
      // Also thrown when Wi-Fi drops during the handshake.
      if (!_wrongPhone) rethrow;
      throw const ConnectionLostException(
        'Another device answered instead of your phone, so the connection was '
        'stopped. If you installed the phone app again, choose "Forget this '
        'phone" and pair again.',
      );
    } on TimeoutException {
      request?.abort();
      rethrow;
    }
  }

  /// Sends a file, and gives up when the network accepts nothing for a while.
  /// Without this a vanished phone would block for many minutes.
  static Future<void> _sendContent(
    HttpClientRequest request,
    Stream<List<int>> content,
  ) async {
    void stalled() => request.abort(TimeoutException('The copy stalled'));
    var watchdog = Timer(bodyTimeout, stalled);
    try {
      await request.addStream(
        content.map((chunk) {
          watchdog.cancel();
          watchdog = Timer(bodyTimeout, stalled);
          return chunk;
        }),
      );
    } finally {
      watchdog.cancel();
    }
  }

  Future<Map<String, dynamic>> json(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    Object? body,
    Stream<List<int>>? content,
    int contentLength = 0,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final response = await send(
      method,
      path,
      query: query,
      headers: headers,
      body: body,
      content: content,
      contentLength: contentLength,
      timeout: timeout,
    );
    final text = await utf8.decodeStream(response.timeout(bodyTimeout));
    return jsonDecode(text) as Map<String, dynamic>;
  }

  void close() => _http.close(force: true);
}

/// One attempt to pair. Show [code], and call [finish] once the person says it
/// matches the phone.
class PairingAttempt {
  PairingAttempt._(this._client, this.code, this._session);

  static Future<PairingAttempt> start({
    required String host,
    required int port,
    required String pcName,
  }) async {
    final client = _PinnedClient(host, port, null);
    try {
      final pcNonce = randomToken();
      final started = await client.json(
        'POST',
        '/v1/pair/start',
        body: {'commitment': pairingCommitment(pcNonce), 'name': pcName},
      );
      final session = started['session'] as String;
      await client.json(
        'POST',
        '/v1/pair/reveal',
        body: {'session': session, 'nonce': pcNonce},
      );
      return PairingAttempt._(
        client,
        pairingCode(
          phoneFingerprint: client.fingerprint!,
          pcNonce: pcNonce,
          phoneNonce: started['nonce'] as String,
        ),
        session,
      );
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  final _PinnedClient _client;
  final String _session;
  final String code;

  /// Waits for the person to accept on the phone.
  late final Future<PairedPhone> accepted = _wait();

  Future<PairedPhone> _wait() async {
    try {
      final result = await _client.json(
        'GET',
        '/v1/pair/result',
        query: {'session': _session},
        timeout: const Duration(minutes: 3),
      );
      return PairedPhone(
        fingerprint: _client.fingerprint!,
        name: result['name'] as String,
        token: result['token'] as String,
        host: _client.host,
        port: _client.port,
      );
    } finally {
      _client.close();
    }
  }

  void cancel() => _client.close();
}

/// Reads files from a paired phone.
class PcClient {
  PcClient(this.phone)
    : _client = _PinnedClient(phone.host, phone.port, phone.fingerprint);

  final PairedPhone phone;
  final _PinnedClient _client;

  /// For the content of files. It connects on its own when it is first used.
  late final transfer = FileTransfer(phone);

  Map<String, String> get _auth => {
    HttpHeaders.authorizationHeader: 'Bearer ${phone.token}',
  };

  /// Lists a folder, or the shared roots when [path] is empty.
  Future<List<RemoteEntry>> list(String path) =>
      _entries('/v1/list', {'path': path});

  /// When [stop] completes first, the request ends, and the phone stops
  /// looking.
  Future<SearchResult> search(SearchQuery query, {Future<void>? stop}) async {
    final response = await _client.send(
      'GET',
      '/v1/search',
      query: query.toQuery(),
      headers: _auth,
    );
    final text = StringBuffer();
    final done = Completer<void>();
    final reading = utf8.decoder
        .bind(response.timeout(bodyTimeout))
        .listen(
          text.write,
          onError: done.completeError,
          onDone: done.complete,
          cancelOnError: true,
        );
    try {
      await Future.any([
        done.future,
        ?stop?.then<void>(
          (_) => throw const FriendlyException('The search was stopped.'),
        ),
      ]);
    } finally {
      // Ends the connection if the answer is not complete.
      unawaited(reading.cancel());
    }
    if (!'$text'.endsWith('}')) throw const SocketException('Cut short');
    final json = jsonDecode('$text') as Map<String, dynamic>;
    if (json['error'] case final String error) throw FriendlyException(error);
    return SearchResult.fromJson(json);
  }

  Future<List<RemoteEntry>> media(
    MediaFilter filter, {
    int offset = 0,
    int limit = 200,
  }) => _entries('/v1/media', {
    ...filter.toQuery(),
    'offset': '$offset',
    'limit': '$limit',
  });

  Future<List<Album>> albums(MediaKind kind) => _list(
    'GET',
    '/v1/albums',
    'albums',
    Album.fromJson,
    query: {'kind': kind.name},
  );

  /// Creates a folder and returns its path.
  Future<String> createFolder(String parent, String name) async {
    final json = await _client.json(
      'POST',
      '/v1/folder',
      headers: _auth,
      body: {'parent': parent, 'name': name},
    );
    return json['path'] as String;
  }

  Future<ChangeResult> rename(String path, String name) async {
    final json = await _client.json(
      'POST',
      '/v1/rename',
      headers: _auth,
      body: {'path': path, 'name': name},
    );
    return ChangeResult.fromJson(json);
  }

  /// Moves items into [folder]. Items whose name is taken come back with
  /// [ChangeResult.clash] and stay where they are.
  Future<List<ChangeResult>> move(
    List<String> paths,
    String folder, {
    Clash clash = Clash.ask,
  }) => _change(
    '/v1/move',
    paths,
    optionsFor: (_) => {'folder': folder, 'clash': clash.name},
  );

  /// Moves items to the phone's trash. Give [versions], from
  /// [RemoteEntry.version] by path, to keep files that changed since then.
  Future<List<ChangeResult>> trash(
    List<String> paths, {
    Map<String, String> versions = const {},
  }) => _change(
    '/v1/trash',
    paths,
    optionsFor: (part) => {
      'versions': {for (final path in part) path: ?versions[path]},
    },
  );

  Future<DuplicateStatus> duplicates() => _duplicates('GET', '');
  Future<DuplicateStatus> findDuplicates() => _duplicates('POST', '/search');
  Future<DuplicateStatus> cancelDuplicates() => _duplicates('POST', '/cancel');

  Future<DuplicateStatus> _duplicates(String method, String action) async =>
      DuplicateStatus.fromJson(
        await _client.json(method, '/v1/duplicates$action', headers: _auth),
      );

  /// Moves duplicates to the trash. The phone keeps any file that has no other
  /// copy left.
  Future<List<ChangeResult>> trashDuplicates(List<String> paths) =>
      _change('/v1/duplicates/trash', paths);

  /// Fails with status 404 when the phone app is too old for [hash].
  Future<void> checkCanHash() =>
      _client.json('GET', '/v1/hash', headers: _auth);

  /// The SHA-256 of a file on the phone, and the version it belongs to. Throws
  /// [CopyCancelled] when [stop] completes first, and the phone stops too.
  Future<({String sha256, String version})> hash(
    String path, {
    Future<void>? stop,
  }) async {
    final response = await _client.send(
      'GET',
      '/v1/hash',
      query: {'path': path},
      headers: _auth,
    );
    final text = StringBuffer();
    final done = Completer<void>();
    final reading = utf8.decoder
        .bind(response.timeout(bodyTimeout))
        .listen(
          text.write,
          onError: done.completeError,
          onDone: done.complete,
          cancelOnError: true,
        );
    try {
      await Future.any([
        done.future,
        ?stop?.then<void>((_) => throw CopyCancelled()),
      ]);
    } finally {
      // Ends the connection if the answer is not complete.
      unawaited(reading.cancel());
    }
    if (!'$text'.endsWith('}')) throw const SocketException('Cut short');
    final json = jsonDecode('$text') as Map<String, dynamic>;
    if (json['error'] case final String error) throw FriendlyException(error);
    return (
      sha256: json['sha256'] as String,
      version: json['version'] as String,
    );
  }

  Future<List<TrashedItem>> listTrash() =>
      _list('GET', '/v1/trash', 'items', TrashedItem.fromJson);

  /// Puts items back, by [TrashedItem.id].
  Future<List<ChangeResult>> restore(List<String> ids) =>
      _change('/v1/trash/restore', ids);

  /// Deletes trashed items, by [TrashedItem.id]. This cannot be undone, so ask
  /// the person first.
  Future<List<ChangeResult>> deleteForever(List<String> ids) =>
      _change('/v1/trash/delete', ids);

  /// Sends long lists in parts, so that no single request takes very long.
  Future<List<ChangeResult>> _change(
    String route,
    List<String> items, {
    Map<String, Object> Function(List<String> part)? optionsFor,
  }) async => [
    for (final part in items.slices(50))
      ...await _list(
        'POST',
        route,
        'results',
        ChangeResult.fromJson,
        body: {...?optionsFor?.call(part), 'items': part},
        timeout: const Duration(minutes: 2),
      ),
  ];

  Future<List<T>> _list<T>(
    String method,
    String route,
    String key,
    T Function(Map<String, dynamic>) parse, {
    Map<String, String> query = const {},
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final json = await _client.json(
      method,
      route,
      query: query,
      headers: _auth,
      body: body,
      timeout: timeout,
    );
    return [
      for (final item in json[key] as List) parse(item as Map<String, dynamic>),
    ];
  }

  Future<UploadStatus> uploadStatus(UploadTarget target) async {
    final json = await _client.json(
      'GET',
      '/v1/upload',
      query: target.toQuery(),
      headers: _auth,
    );
    return UploadStatus.fromJson(json);
  }

  Future<void> discardUpload(UploadTarget target) => _client.json(
    'DELETE',
    '/v1/upload',
    query: target.toQuery(),
    headers: _auth,
    timeout: const Duration(seconds: 5),
  );

  /// Sends the rest of a file and returns its path on the phone.
  Future<String> upload(
    UploadTarget target,
    int offset,
    Clash clash,
    Stream<List<int>> content,
  ) async {
    try {
      final json = await _client.json(
        'PUT',
        '/v1/upload',
        query: {...target.toQuery(), 'offset': '$offset', 'clash': clash.name},
        headers: _auth,
        content: content,
        contentLength: target.size - offset,
        timeout: const Duration(seconds: 60),
      );
      return json['path'] as String;
    } on FriendlyException catch (error) {
      // Out of step after a drop. Asking for the offset again solves it.
      if (error.status == 416) throw ConnectionLostException(error.message);
      rethrow;
    }
  }

  Future<List<RemoteEntry>> _entries(String route, Map<String, String> query) =>
      _list('GET', route, 'entries', RemoteEntry.fromJson, query: query);

  Future<FileDetails> details(String path) async {
    final json = await _client.json(
      'GET',
      '/v1/details',
      query: {'path': path},
      headers: _auth,
    );
    return FileDetails.fromJson(json['details'] as Map<String, dynamic>);
  }

  Future<Uint8List> thumbnail(String path, int size) async {
    final response = await _client.send(
      'GET',
      '/v1/thumbnail',
      query: {'path': path, 'size': '$size'},
      headers: _auth,
    );
    final bytes = BytesBuilder(copy: false);
    await response.timeout(bodyTimeout).forEach(bytes.add);
    return bytes.takeBytes();
  }

  /// Opens a file, continuing from [offset] if it is still the version
  /// identified by [etag].
  Future<HttpClientResponse> openFile(
    String path, {
    int offset = 0,
    String? etag,
  }) => _client.send(
    'GET',
    '/v1/file',
    query: {'path': path},
    headers: {
      ..._auth,
      if (offset > 0 && etag != null) ...{
        HttpHeaders.rangeHeader: 'bytes=$offset-',
        HttpHeaders.ifRangeHeader: etag,
      },
    },
  );

  Future<StorageStatus> storageStatus() => _storage('GET', 'status');

  /// Starts adding up folder sizes on the phone, unless it is already doing so.
  Future<StorageStatus> scanStorage() => _storage('POST', 'scan');

  Future<StorageStatus> cancelStorageScan() => _storage('POST', 'cancel');

  Future<StorageStatus> _storage(String method, String action) async =>
      StorageStatus.fromJson(
        await _client.json(method, '/v1/storage/$action', headers: _auth),
      );

  /// The items in a scanned folder, or the shared roots when [path] is empty.
  Future<List<StorageEntry>> storageFolder(String path) async {
    final json = await _client.json(
      'GET',
      '/v1/storage/folder',
      query: {'path': path},
      headers: _auth,
    );
    return [
      for (final entry in json['entries'] as List)
        StorageEntry.fromJson(entry as Map<String, dynamic>),
    ];
  }

  /// How much each group of files that may be cleaned up holds.
  Future<Map<CleanGroup, FolderTotal>> cleanTotals(CleanFilter filter) async {
    final json = await _client.json(
      'GET',
      '/v1/storage/clean',
      query: filter.toQuery(),
      headers: _auth,
    );
    return {
      for (final group in CleanGroup.values)
        group: FolderTotal.fromJson(json[group.name] as Map<String, dynamic>),
    };
  }

  /// The files of one group, or only those of one [kind].
  Future<CleanList> cleanFiles(
    CleanGroup group,
    CleanFilter filter, [
    FileKind? kind,
  ]) async {
    final list = CleanList.fromJson(
      await _client.json(
        'GET',
        '/v1/storage/clean/files',
        query: {'group': group.name, 'kind': ?kind?.name, ...filter.toQuery()},
        headers: _auth,
      ),
    );
    // An older phone app does not know every age, and would offer new files as
    // old ones. A day more, because the clocks may differ.
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    if (filter.otherDays > 0 &&
        list.files.any((file) => !filter.matches(group, file, tomorrow))) {
      throw const FriendlyException(
        'Update the app on the phone to choose an age here.',
      );
    }
    return list;
  }

  Future<List<RemoteEntry>> largestFiles([FileKind? kind]) =>
      _entries('/v1/storage/largest', {if (kind != null) 'kind': kind.name});

  /// Asks the phone to forget this PC.
  Future<void> unpair() => _client.json(
    'POST',
    '/v1/unpair',
    headers: _auth,
    timeout: const Duration(seconds: 5),
  );

  void close() {
    _client.close();
    transfer.close();
  }
}
