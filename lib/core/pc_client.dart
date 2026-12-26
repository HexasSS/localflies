import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'identity.dart';
import 'models.dart';
import 'pairing.dart';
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
    try {
      request = await _http.openUrl(method, uri);
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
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
    } on HandshakeException {
      // Also thrown when Wi-Fi drops during the handshake.
      if (!_wrongPhone) rethrow;
      throw const ConnectionLostException(
        'Another device answered instead of your phone, so the connection was '
        'stopped.',
      );
    } on TimeoutException {
      request?.abort();
      rethrow;
    }
  }

  Future<Map<String, dynamic>> json(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final response = await send(
      method,
      path,
      query: query,
      headers: headers,
      body: body,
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

  Map<String, String> get _auth => {
    HttpHeaders.authorizationHeader: 'Bearer ${phone.token}',
  };

  /// Lists a folder, or the shared roots when [path] is empty.
  Future<List<RemoteEntry>> list(String path) =>
      _entries('/v1/list', {'path': path});

  Future<List<RemoteEntry>> media({
    MediaKind kind = MediaKind.all,
    int offset = 0,
    int limit = 200,
  }) => _entries('/v1/media', {
    'kind': kind.name,
    'offset': '$offset',
    'limit': '$limit',
  });

  Future<List<RemoteEntry>> _entries(
    String route,
    Map<String, String> query,
  ) async {
    final json = await _client.json('GET', route, query: query, headers: _auth);
    return [
      for (final entry in json['entries'] as List)
        RemoteEntry.fromJson(entry as Map<String, dynamic>),
    ];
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

  Future<List<RemoteEntry>> largestFiles([FileKind? kind]) => _entries(
    '/v1/storage/largest',
    {if (kind != null) 'kind': kind.name},
  );

  /// Asks the phone to forget this PC.
  Future<void> unpair() => _client.json(
    'POST',
    '/v1/unpair',
    headers: _auth,
    timeout: const Duration(seconds: 5),
  );

  void close() => _client.close();
}
