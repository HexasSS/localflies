import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import 'cleaning.dart';
import 'duplicates.dart';
import 'file_search.dart';
import 'identity.dart';
import 'models.dart';
import 'pairing.dart';
import 'pc_client.dart' show bodyTimeout;
import 'phone_changes.dart';
import 'shared_tree.dart';
import 'storage_scan.dart';

class PairedPc {
  PairedPc({required this.name, required this.tokenHash, required this.added});

  factory PairedPc.fromJson(Map<String, dynamic> json) => PairedPc(
    name: json['name'] as String,
    tokenHash: json['tokenHash'] as String,
    added: DateTime.fromMillisecondsSinceEpoch(json['added'] as int),
  );

  final String name;

  /// Only a hash is kept, so the stored file does not contain a usable token.
  final String tokenHash;
  final DateTime added;

  Map<String, dynamic> toJson() => {
    'name': name,
    'tokenHash': tokenHash,
    'added': added.millisecondsSinceEpoch,
  };
}

/// A pairing attempt whose code is showing on the phone.
class PairingRequest {
  PairingRequest._(this.id, this.pcName, this._commitment, this._phoneNonce);

  final String id;
  final String pcName;
  final String _commitment;
  final String _phoneNonce;
  String? code;
  final _answer = Completer<String?>();
  Timer? _revealTimer;
}

typedef MediaPage = Future<List<RemoteEntry>> Function(
  MediaFilter filter,
  int offset,
  int limit,
);

/// Folders with photos or videos, the most recently used first.
typedef AlbumList = Future<List<Album>> Function(MediaKind kind);

/// A JPEG no larger than [size] pixels on its long edge, or null.
typedef Thumbnailer = Future<Uint8List?> Function(String file, int size);

/// What the photo or video says about itself, as [FileDetails] reads it.
typedef Describer = Future<Map<String, Object?>> Function(String file);

/// The HTTPS server that runs on the phone.
class PhoneServer {
  PhoneServer({
    required this.identity,
    required this.deviceName,
    required this.tree,
    required this.media,
    required this.albums,
    required this.thumbnail,
    this.details,
    this.space,
    List<PairedPc> paired = const [],
    this.onChanged,
    this.onFilesChanged,
    this.collectWindow = pairingWindow,
    this.indexWait = const Duration(seconds: 5),
    this.search = SearchRun.new,
  }) : paired = [...paired],
       scanner = StorageScanner(tree.roots),
       duplicates = DuplicateFinder(tree.roots);

  static const pairingWindow = Duration(minutes: 2);

  /// How long a PC may take between its two pairing messages.
  static const revealWindow = Duration(seconds: 10);

  final Identity identity;
  final String deviceName;
  final SharedTree tree;
  final MediaPage media;
  final AlbumList albums;
  late final changes = PhoneChanges(tree, onChanged: _index);

  /// Gets the paths that a change touched. Completes when Android's photo index
  /// has followed.
  final FutureOr<void> Function(List<String> paths)? onFilesChanged;

  /// The longest that a request for photos waits for the index.
  final Duration indexWait;

  final _indexing = <Future<void>>{};
  final Thumbnailer thumbnail;
  final Describer? details;
  final SearchRun Function(Map<String, String> roots, SearchQuery query) search;

  /// The search that runs for each PC.
  final _searches = <PairedPc, SearchRun>{};

  /// The size of each shared storage by root name, if the phone can tell.
  final Future<Map<String, VolumeSpace>> Function()? space;
  final StorageScanner scanner;
  final DuplicateFinder duplicates;
  final List<PairedPc> paired;

  /// How long a PC may take to collect its key after the phone accepted.
  final Duration collectWindow;

  /// Called when pairing state or the paired list changes.
  final void Function()? onChanged;

  PairingRequest? pairingRequest;

  /// The last answered request, kept so that a PC that asks for the result
  /// after the person has answered on the phone still gets it once.
  PairingRequest? _answered;
  PairedPc? _uncollected;
  Timer? _answeredTimer;
  DateTime? _pairingUntil;
  Timer? _pairingTimer;
  HttpServer? _server;

  int get port => _server!.port;
  bool get isRunning => _server != null;
  bool get isPairingOpen => _pairingUntil?.isAfter(DateTime.now()) ?? false;

  Future<void> start({int port = defaultPort, Object? address}) async {
    final server = await HttpServer.bindSecure(
      address ?? InternetAddress.anyIPv4,
      port,
      identity.serverContext(),
    );
    server.idleTimeout = const Duration(seconds: 60);
    server.autoCompress = false;
    _server = server;
    // A failed handshake (a port scanner, a wrong certificate) arrives here as
    // a stream error and must not stop the server.
    server.listen(_handle, onError: (Object _) {});
  }

  Future<void> stop() async {
    closePairing();
    _dropUncollected();
    scanner.cancel();
    duplicates.cancel();
    for (final run in _searches.values) {
      run.cancel();
    }
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  /// Lets one new PC ask to pair. Outside this window all requests to pair are
  /// refused, so strangers on the network cannot make the phone prompt.
  void openPairing() {
    closePairing();
    _pairingUntil = DateTime.now().add(pairingWindow);
    _pairingTimer = Timer(pairingWindow, closePairing);
    onChanged?.call();
  }

  void closePairing() {
    _pairingTimer?.cancel();
    _pairingUntil = null;
    final request = pairingRequest;
    request?._revealTimer?.cancel();
    pairingRequest = null;
    if (request != null && !request._answer.isCompleted) {
      request._answer.complete(null);
    }
    onChanged?.call();
  }

  void acceptPairing() {
    final request = pairingRequest;
    if (request == null || request.code == null || !isPairingOpen) return;
    _dropUncollected();
    final token = randomToken();
    final pc = PairedPc(
      name: request.pcName,
      tokenHash: sha256Hex(utf8.encode(token)),
      added: DateTime.now(),
    );
    // Pairing the same computer again replaces its old key.
    paired
      ..removeWhere((other) => other.name == pc.name)
      ..add(pc);
    _uncollected = pc;
    request._answer.complete(token);
    _answered = request;
    _answeredTimer = Timer(collectWindow, _dropUncollected);
    closePairing();
  }

  /// Removes a PC that was accepted but never came for its key.
  void _dropUncollected() {
    _answeredTimer?.cancel();
    _answered = null;
    final pc = _uncollected;
    _uncollected = null;
    if (pc != null) removePc(pc);
  }

  void removePc(PairedPc pc) {
    paired.remove(pc);
    _searches[pc]?.cancel();
    onChanged?.call();
  }

  PairedPc? _authorize(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null || !header.startsWith('Bearer ')) return null;
    final hash = sha256Hex(utf8.encode(header.substring(7)));
    for (final pc in paired) {
      if (pc.tokenHash == hash) return pc;
    }
    return null;
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      await _route(request);
    } on FriendlyException catch (error) {
      await _reply(request, {'error': error.message}, error.status ?? 400);
    } on FormatException {
      await _reply(request, {'error': 'Bad request.'}, 400);
    } catch (_) {
      // Either the PC went away mid-reply or a file could not be read. The
      // headers may already be out, so cutting the connection is the only way
      // to tell the PC that the reply is incomplete.
      try {
        await _reply(request, {'error': 'The phone could not do that.'}, 500);
      } catch (_) {
        (await request.response.detachSocket(writeHeaders: false)).destroy();
      }
    }
  }

  Future<void> _route(HttpRequest request) async {
    final query = request.uri.queryParameters;
    final route = '${request.method} ${request.uri.path}';
    switch (route) {
      case 'POST /v1/pair/start':
        return _reply(request, _startPairing(await _readBody(request)));
      case 'POST /v1/pair/reveal':
        return _reply(request, _revealPairing(await _readBody(request)));
      case 'GET /v1/pair/result':
        final answered = _answered;
        final pairing = answered != null && answered.id == query['session']
            ? answered
            : _pairingById(query['session']);
        final token = await pairing._answer.future;
        if (token == null) {
          throw const FriendlyException(
            'Pairing was declined or timed out on the phone.',
            status: 403,
          );
        }
        await _reply(request, {'token': token, 'name': deviceName});
        if (identical(_answered, pairing)) {
          _uncollected = null;
          _dropUncollected();
        }
        return;
    }

    final pc = _authorize(request);
    if (pc == null) {
      throw const FriendlyException(
        'This computer is not paired with the phone.',
        status: 401,
      );
    }
    switch (route) {
      case 'POST /v1/unpair':
        removePc(pc);
        return _reply(request, {'ok': true});
      case 'GET /v1/list':
        final path = query['path'] ?? '';
        final entries = path.isEmpty ? tree.listRoots() : await tree.list(path);
        return _reply(request, {'entries': entries});
      case 'GET /v1/search':
        return _sendSearch(request, SearchQuery.fromQuery(query), pc);
      case 'GET /v1/media':
        final filter = MediaFilter.fromQuery(query);
        final offset = max(0, int.parse(query['offset'] ?? '0'));
        final limit = int.parse(query['limit'] ?? '200').clamp(1, 500);
        await _indexed();
        return _reply(request, {'entries': await media(filter, offset, limit)});
      case 'GET /v1/albums':
        final kind = _choice(MediaKind.values, query['kind'] ?? 'all');
        await _indexed();
        return _reply(request, {'albums': await albums(kind)});
      case 'GET /v1/details':
        final file = await tree.resolve(query['path'] ?? '');
        if (await FileSystemEntity.type(file) != FileSystemEntityType.file) {
          throw const FriendlyException('No such file.', status: 404);
        }
        return _reply(request, {'details': await details?.call(file) ?? {}});
      case 'GET /v1/thumbnail':
        final size = int.parse(query['size'] ?? '256').clamp(64, 4096);
        final file = await tree.resolve(query['path'] ?? '');
        final bytes = await thumbnail(file, size);
        if (bytes == null) {
          throw const FriendlyException('No preview.', status: 404);
        }
        request.response.headers.contentType = ContentType('image', 'jpeg');
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
        return;
      case 'GET /v1/storage/status':
        return _reply(request, (await _storageStatus()).toJson());
      case 'POST /v1/storage/scan':
        await scanner.start();
        return _reply(request, (await _storageStatus()).toJson());
      case 'POST /v1/storage/cancel':
        scanner.cancel();
        return _reply(request, (await _storageStatus()).toJson());
      case 'GET /v1/storage/folder':
        return _reply(request, {
          'entries': await _storageFolder(query['path'] ?? ''),
        });
      case 'GET /v1/storage/largest':
        final name = query['kind'];
        final kind = FileKind.values.asNameMap()[name];
        if (name != null && kind == null) throw const FormatException();
        return _reply(request, {
          'entries': await _current(_scanned().largest(kind)),
        });
      case 'GET /v1/storage/clean':
        final filter = CleanFilter.fromQuery(query);
        return _reply(request, {
          for (final group in CleanGroup.values)
            group.name: (await _clean(group, filter)).total,
        });
      case 'GET /v1/storage/clean/files':
        final group = _choice(CleanGroup.values, query['group']);
        final kind = query['kind'] == null
            ? null
            : _choice(FileKind.values, query['kind']);
        final list = await _clean(group, CleanFilter.fromQuery(query), kind);
        return _reply(request, list.toJson());
      case 'GET /v1/duplicates':
        return _reply(request, (await _duplicateStatus()).toJson());
      case 'POST /v1/duplicates/search':
        await duplicates.start(scanner);
        return _reply(request, (await _duplicateStatus()).toJson());
      case 'POST /v1/duplicates/cancel':
        duplicates.cancel();
        return _reply(request, (await _duplicateStatus()).toJson());
      case 'GET /v1/hash':
        // Without a path, the PC only asks whether this app can check copies.
        if (!query.containsKey('path')) return _reply(request, {'ok': true});
        return _sendHash(request, await tree.resolve(query['path'] ?? ''), pc);
      case 'GET /v1/file':
        return _sendFile(request, await tree.resolve(query['path'] ?? ''), pc);
    }
    return _change(request, route, query, pc);
  }

  /// The files of a group. The largest ones, which matter most for the total,
  /// are checked to be there still.
  Future<CleanList> _clean(
    CleanGroup group,
    CleanFilter filter, [
    FileKind? kind,
  ]) async {
    final scanned = _scanned();
    final files = [
      for (final file in scanned.clean(group, filter))
        if (kind == null || FileKind.of(file) == kind) file,
    ];
    final shown = <RemoteEntry>[];
    final total = _total(files);
    // Files that other apps removed must not take the place of others.
    for (final some in files.slices(CleanList.most)) {
      final there = await _unchanged(some);
      final paths = {for (final file in there) file.path};
      for (final file in some) {
        if (paths.contains(file.path)) continue;
        scanned.drop(file);
        total
          ..files -= 1
          ..bytes -= file.size;
      }
      shown.addAll(there);
      if (shown.length >= CleanList.most) break;
    }
    return CleanList(shown.take(CleanList.most).toList(), total);
  }

  static FolderTotal _total(Iterable<RemoteEntry> files) {
    final total = FolderTotal();
    for (final file in files) {
      total
        ..files += 1
        ..bytes += file.size;
    }
    return total;
  }

  /// Leaves out scanned files that other apps have removed or changed since.
  Future<List<RemoteEntry>> _unchanged(List<RemoteEntry> files) async {
    final checked = await Future.wait(files.map(tree.isUnchanged));
    return [
      for (final (index, file) in files.indexed)
        if (checked[index]) file,
    ];
  }

  /// Scanned files that are still there, with their size and date of now.
  Future<List<RemoteEntry>> _current(List<RemoteEntry> files) async {
    final found = await Future.wait([
      for (final file in files)
        () async {
          try {
            final stat = await FileStat.stat(await tree.resolve(file.path));
            if (stat.type != FileSystemEntityType.file) return null;
            return RemoteEntry(
              path: file.path,
              isFolder: false,
              size: stat.size,
              modified: stat.modified,
              taken: file.taken,
              isVideo: file.isVideo,
            );
          } on FriendlyException {
            return null;
          }
        }(),
    ]);
    return found.nonNulls.toList();
  }

  Future<DuplicateStatus> _duplicateStatus() async {
    // While a search runs, the PC only asks how far it is.
    final isRunning = duplicates.state == ScanState.running;
    final all = [
      if (!isRunning)
        for (final group in duplicates.groups) await _unchanged(group),
    ].where((group) => group.length > 1).toList();
    return DuplicateStatus(
      state: duplicates.state,
      finished: duplicates.finished,
      bytesDone: duplicates.bytesDone,
      bytesTotal: duplicates.bytesTotal,
      groups: all.take(DuplicateStatus.mostGroups).toList(),
      extra: _total(all.expand((group) => group.skip(1))),
    );
  }

  /// Moves duplicates to the trash, but only while another file with the same
  /// content stays where it is.
  Future<List<ChangeResult>> _trashDuplicates(
    List<String> paths,
    StillAllowed isAllowed,
  ) async {
    final going = paths.toSet();
    final found = <String, (RemoteEntry, List<RemoteEntry>)>{
      for (final group in duplicates.groups)
        for (final file in group)
          if (going.contains(file.path))
            file.path: (
              file,
              [
                for (final other in group)
                  if (!going.contains(other.path)) other,
              ],
            ),
    };
    return changes.trash(
      paths,
      versions: {
        for (final MapEntry(:key, value: (file, _)) in found.entries)
          key: file.version,
      },
      check: (path) async {
        final others = found[path]?.$2 ?? const [];
        for (final other in others) {
          if (await tree.isUnchanged(other)) return;
        }
        throw const FriendlyException(
          'No other copy of it was found, so it was kept.',
        );
      },
      isAllowed: isAllowed,
    );
  }

  void _index(List<String> paths) {
    for (final path in paths) {
      if (tree.toRemote(path) case final remote?) {
        scanner.changed(
          remote,
          exists:
              FileSystemEntity.typeSync(path, followLinks: false) !=
              FileSystemEntityType.notFound,
        );
      }
    }
    final Future<void> done = Future.sync(() => onFilesChanged?.call(paths))
        // The change itself happened, whatever the index says.
        .catchError((Object _) {});
    _indexing.add(done);
    done.whenComplete(() => _indexing.remove(done));
  }

  /// Waits until the photo index shows the changes so far, so that the PC does
  /// not reload the old state. Only reading the index waits, so a copy of many
  /// small files does not.
  Future<void> _indexed() =>
      Future.wait(_indexing.toList())
          .timeout(indexWait, onTimeout: () => const []);

  Future<void> _change(
    HttpRequest request,
    String route,
    Map<String, String> query,
    PairedPc pc,
  ) async {
    bool isAllowed() => isRunning && paired.contains(pc);
    Future<Map<String, dynamic>> body() => _readBody(request, 1 << 20);
    List<String> items(Map<String, dynamic> body) => switch (body['items']) {
      final List items => [for (final item in items) _text(item)],
      _ => throw const FormatException(),
    };
    switch (route) {
      case 'POST /v1/folder':
        final options = await body();
        final path = await changes.createFolder(
          _text(options['parent']),
          _text(options['name']),
        );
        return _reply(request, {'path': path});
      case 'POST /v1/rename':
        final options = await body();
        final result = await changes.rename(
          _text(options['path']),
          _text(options['name']),
        );
        return _reply(request, result.toJson());
      case 'POST /v1/move':
        final options = await body();
        final results = await changes.move(
          items(options),
          _text(options['folder']),
          _choice(Clash.values, options['clash']),
          isAllowed: isAllowed,
        );
        return _reply(request, {'results': results});
      case 'POST /v1/trash':
        final options = await body();
        final versions = options['versions'] ?? <String, dynamic>{};
        if (versions is! Map<String, dynamic>) throw const FormatException();
        final results = await changes.trash(
          items(options),
          versions: versions.map((path, it) => MapEntry(path, _text(it))),
          isAllowed: isAllowed,
        );
        return _reply(request, {'results': results});
      case 'POST /v1/duplicates/trash':
        final results = await _trashDuplicates(items(await body()), isAllowed);
        return _reply(request, {'results': results});
      case 'GET /v1/trash':
        return _reply(request, {'items': await changes.listTrash()});
      case 'POST /v1/trash/restore':
        final results = await changes.restore(
          items(await body()),
          isAllowed: isAllowed,
        );
        return _reply(request, {'results': results});
      case 'POST /v1/trash/delete':
        final results = await changes.deleteForever(
          items(await body()),
          isAllowed: isAllowed,
        );
        return _reply(request, {'results': results});
      case 'GET /v1/upload':
        final status = await changes.uploadStatus(
          UploadTarget.fromQuery(query),
        );
        return _reply(request, status.toJson());
      case 'DELETE /v1/upload':
        await changes.discardUpload(UploadTarget.fromQuery(query));
        return _reply(request, {'ok': true});
      case 'PUT /v1/upload':
        final path = await changes.upload(
          UploadTarget.fromQuery(query),
          int.parse(query['offset'] ?? ''),
          _choice(Clash.values, query['clash']),
          request.timeout(bodyTimeout).map((chunk) => _whilePaired(pc, chunk)),
          isAllowed: isAllowed,
        );
        return _reply(request, {'path': path});
    }
    throw const FriendlyException('Not found.', status: 404);
  }

  Future<StorageStatus> _storageStatus() async => StorageStatus(
    state: scanner.state,
    files: scanner.files,
    bytes: scanner.bytes,
    finished: scanner.finished,
    volumes: await space?.call() ?? const {},
    scanned: {
      if (scanner.result case final result?)
        for (final root in tree.roots.keys) root: result.folders[root]!.bytes,
    },
    trash: scanner.result?.trash ?? const {},
    kinds: scanner.result?.kinds ?? const {},
  );

  ScanResult _scanned() =>
      scanner.result ??
      (throw const FriendlyException('Scan the phone first.', status: 409));

  /// The items in a folder, largest first. Files are read now, folder sizes
  /// come from the last scan.
  Future<List<StorageEntry>> _storageFolder(String path) async {
    final folders = _scanned().folders;
    if (folders[path]?.closed ?? false) {
      // Android may list it as empty, which would be wrong to pass on.
      throw const FriendlyException(
        'Android does not allow this folder to be opened.',
        status: 403,
      );
    }
    final entries = path.isEmpty ? tree.listRoots() : await tree.list(path);
    return [
      for (final entry in entries)
        if (entry.isFolder)
          StorageEntry(
            entry: entry,
            bytes: folders[entry.path]?.bytes ?? 0,
            files: folders[entry.path]?.files ?? 0,
            closed: folders[entry.path]?.closed ?? false,
            unscanned: !folders.containsKey(entry.path),
          )
        else
          StorageEntry(entry: entry, bytes: entry.size, files: 1),
    ]..sort((a, b) => b.bytes.compareTo(a.bytes));
  }

  /// Cuts a running copy when its computer is removed.
  List<int> _whilePaired(PairedPc pc, List<int> chunk) => paired.contains(pc)
      ? chunk
      : throw const SocketException('This computer was removed');

  static String _text(Object? value) =>
      value is String ? value : throw const FormatException();

  static T _choice<T extends Enum>(List<T> values, Object? name) =>
      values.asNameMap()[name] ?? (throw const FormatException());

  Map<String, dynamic> _startPairing(Map<String, dynamic> body) {
    if (!isPairingOpen) {
      throw const FriendlyException(
        'Tap "Pair a computer" on the phone first.',
        status: 403,
      );
    }
    if (pairingRequest != null) {
      throw const FriendlyException(
        'The phone is already pairing. Cancel there and try again.',
        status: 409,
      );
    }
    final commitment = body['commitment'];
    final name = body['name'];
    if (commitment is! String || commitment.length != 64 || name is! String) {
      throw const FormatException();
    }
    final cleanName = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
    final request = PairingRequest._(
      randomToken(),
      cleanName.isEmpty
          ? 'Computer'
          : String.fromCharCodes(cleanName.runes.take(40)),
      commitment,
      randomToken(),
    );
    request._revealTimer = Timer(revealWindow, () {
      // Each window gives one try. Someone who may abandon an attempt and start
      // another learns a new code each time, before it shows on the phone, and
      // could wait for one that matches a code on a computer.
      if (identical(pairingRequest, request)) closePairing();
    });
    pairingRequest = request;
    return {'session': request.id, 'nonce': request._phoneNonce};
  }

  Map<String, dynamic> _revealPairing(Map<String, dynamic> body) {
    final request = _pairingById(body['session']);
    final nonce = body['nonce'];
    if (nonce is! String ||
        request.code != null ||
        pairingCommitment(nonce) != request._commitment) {
      closePairing();
      throw const FriendlyException('Pairing failed. Try again.', status: 403);
    }
    request._revealTimer?.cancel();
    request.code = pairingCode(
      phoneFingerprint: identity.fingerprint,
      pcNonce: nonce,
      phoneNonce: request._phoneNonce,
    );
    onChanged?.call();
    return {'ok': true};
  }

  PairingRequest _pairingById(Object? id) {
    final request = pairingRequest;
    if (request == null || request.id != id) {
      throw const FriendlyException(
        'Pairing was declined or timed out on the phone.',
        status: 403,
      );
    }
    return request;
  }

  Future<void> _sendFile(HttpRequest request, String path, PairedPc pc) async {
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const FriendlyException('That is not a file.', status: 400);
    }
    final etag = '"${stat.size}-${stat.modified.millisecondsSinceEpoch}"';
    final response = request.response;
    response.headers
      ..contentType = ContentType.binary
      ..set(HttpHeaders.etagHeader, etag)
      ..set(HttpHeaders.acceptRangesHeader, 'bytes');

    var start = 0;
    final range = RegExp(r'^bytes=(\d+)-$')
        .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range != null &&
        request.headers.value(HttpHeaders.ifRangeHeader) == etag) {
      final wanted = int.parse(range[1]!);
      if (wanted < stat.size) {
        start = wanted;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${stat.size - 1}/${stat.size}',
        );
      }
    }
    response.contentLength = stat.size - start;
    await response.addStream(
      file.openRead(start, stat.size).map((chunk) => _whilePaired(pc, chunk)),
    );
    await response.close();
  }

  static const _hashSign = Duration(seconds: 1);

  /// How many files are being hashed for a PC right now.
  int hashing = 0;

  /// Answers with the SHA-256 of a file. Reading a long video takes a while, so
  /// spaces, which JSON allows, show the PC that the phone is still at it.
  Future<void> _sendHash(HttpRequest request, String path, PairedPc pc) async {
    Future<String> version() async {
      final stat = await FileStat.stat(path);
      if (stat.type != FileSystemEntityType.file) {
        throw const FriendlyException('That is not a file.', status: 400);
      }
      return '${stat.size}-${stat.modified.millisecondsSinceEpoch}';
    }

    final before = await version();
    // The answer goes to the socket itself. Dart's HTTP server does not tell
    // when the other side is gone, and hashing for nobody costs battery.
    final response = request.response
      ..headers.contentType = ContentType.json
      ..headers.chunkedTransferEncoding = false
      ..persistentConnection = false;
    final socket = await response.detachSocket();
    final stop = Completer<void>();
    void end() {
      if (!stop.isCompleted) stop.complete();
    }

    socket.done.ignore();
    socket.listen((_) {}, onDone: end, onError: (Object _) => end());
    final sign = Timer.periodic(_hashSign, (_) {
      isRunning && paired.contains(pc) ? socket.write(' ') : end();
    });
    String? hash;
    hashing++;
    try {
      hash = await hashFile(path, stop: stop.future);
    } on FileSystemException {
      // Answered below.
    } finally {
      hashing--;
      sign.cancel();
    }
    if (stop.isCompleted || !paired.contains(pc)) return socket.destroy();
    String? after;
    try {
      after = await version();
    } on FriendlyException {
      // It was removed meanwhile.
    }
    socket.write(
      jsonEncode(
        hash != null && after == before
            ? {'sha256': hash, 'version': before}
            : {'error': 'The file changed on the phone while it was checked.'},
      ),
    );
    await socket.close();
  }

  static const _searchSign = Duration(seconds: 1);

  /// Answers a search. Looking can take long, so spaces, which JSON allows,
  /// show the PC that the phone is still at it. A newer search of the same PC
  /// stops this one, and so does a PC that hangs up.
  Future<void> _sendSearch(
    HttpRequest request,
    SearchQuery query,
    PairedPc pc,
  ) async {
    _searches[pc]?.cancel();
    final run = _searches[pc] = search(tree.roots, query);
    try {
      // The answer goes to the socket itself. Dart's HTTP server does not tell
      // when the other side is gone.
      final response = request.response
        ..headers.contentType = ContentType.json
        ..headers.chunkedTransferEncoding = false
        ..persistentConnection = false;
      final socket = await response.detachSocket();
      socket.done.ignore();
      socket.listen(
        (_) {},
        onDone: run.cancel,
        onError: (Object _) => run.cancel(),
      );
      final sign = Timer.periodic(_searchSign, (_) => socket.write(' '));
      final found = await run.result;
      sign.cancel();
      // Access may have ended while the phone was looking.
      if (!isRunning || !paired.contains(pc)) return socket.destroy();
      socket.write(
        jsonEncode(
          found ??
              {
                'error': run.isCancelled
                    ? 'A newer search replaced this one.'
                    : 'The phone could not search.',
              },
        ),
      );
      await socket.close();
    } finally {
      run.cancel();
      if (identical(_searches[pc], run)) _searches.remove(pc);
    }
  }

  /// How long a request body, which is never a file, may take in all.
  static const _bodyLimit = Duration(seconds: 30);

  Future<Map<String, dynamic>> _readBody(
    HttpRequest request, [
    int limit = 4096,
  ]) async {
    final took = Stopwatch()..start();
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request.timeout(const Duration(seconds: 10))) {
      bytes.add(chunk);
      // Without the time, a stranger could hold a connection with a byte now
      // and then.
      if (bytes.length > limit || took.elapsed > _bodyLimit) {
        throw const FormatException();
      }
    }
    final body = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (body is! Map<String, dynamic>) throw const FormatException();
    return body;
  }

  Future<void> _reply(
    HttpRequest request,
    Map<String, dynamic> body, [
    int status = 200,
  ]) async {
    final bytes = utf8.encode(jsonEncode(body));
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..contentLength = bytes.length
      ..add(bytes);
    await request.response.close();
  }
}
