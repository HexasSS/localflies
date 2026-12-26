import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/discovery.dart';
import '../core/identity.dart';
import '../core/media_row.dart';
import '../core/models.dart';
import '../core/phone_server.dart';
import '../core/shared_tree.dart';
import '../core/storage_scan.dart';
import '../core/store.dart';

/// Runs the server on the phone and keeps what the screen shows.
class PhoneState extends ChangeNotifier {
  PhoneState(this._store);

  static const _channel = MethodChannel('localfiles/phone');

  final JsonStore _store;
  final _discovery = DiscoveryResponder();
  late Identity _identity;
  List<PairedPc> _paired = [];

  /// Set before the server starts, so that removing a PC always reaches it.
  PhoneServer? _server;
  Timer? _addressTimer;

  bool hasFileAccess = false;
  bool hasNotifications = true;
  bool isBatteryUnrestricted = true;
  bool isSharing = false;
  bool isBusy = false;
  String? error;
  String _deviceName = '';
  List<String> addresses = [];

  bool get isPairingOpen => _server?.isPairingOpen ?? false;
  List<PairedPc> get paired => _paired;

  /// The request whose code the person must compare, if any.
  PairingRequest? get pairing {
    final request = _server?.pairingRequest;
    return request?.code == null ? null : request;
  }

  Future<void> load() async {
    final saved = await _store.read();
    if (saved['identity'] case final Map<String, dynamic> identity) {
      _identity = Identity.fromJson(identity);
      _paired = [
        for (final pc in saved['paired'] as List? ?? [])
          PairedPc.fromJson(pc as Map<String, dynamic>),
      ];
    } else {
      _identity = await compute((_) => Identity.generate(), null);
      await _save();
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopRequested') await stop();
    });
    await refreshPermissions();
  }

  Future<void> _save() =>
      _store.write({'identity': _identity.toJson(), 'paired': _paired});

  Future<void> refreshPermissions() async {
    hasFileAccess = await _channel.invokeMethod<bool>('hasFileAccess') ?? false;
    isBatteryUnrestricted =
        await _channel.invokeMethod<bool>('isBatteryUnrestricted') ?? true;
    hasNotifications =
        await _channel.invokeMethod<bool>('hasNotifications') ?? true;
    if (isSharing) await _refreshAddresses();
    if (!hasFileAccess && isSharing) await stop();
    notifyListeners();
  }

  Future<void> askFileAccess() => _channel.invokeMethod('askFileAccess');
  Future<void> askNotifications() =>
      _channel.invokeMethod('openNotificationSettings');
  Future<void> askBattery() => _channel.invokeMethod('askBatteryUnrestricted');

  Future<void> start() async {
    if (isBusy || isSharing) return;
    isBusy = true;
    error = null;
    notifyListeners();
    PhoneServer? server;
    try {
      // Android shows the "sharing is on" notification only after asking.
      hasNotifications =
          await _channel.invokeMethod<bool>('askNotifications') ?? false;
      final name = await _channel.invokeMethod<String>('deviceName') ?? 'Phone';
      final roots = await _channel.invokeMapMethod<String, String>('roots');
      final tree = SharedTree(roots ?? {});
      server = PhoneServer(
        identity: _identity,
        deviceName: name,
        tree: tree,
        media: (filter, offset, limit) => _media(tree, filter, offset, limit),
        albums: (kind) => _albums(tree, kind),
        onFilesChanged: (paths) => _channel.invokeMethod('scan', paths),
        thumbnail: (file, size) => _channel.invokeMethod<Uint8List>(
          'thumbnail',
          {'path': file, 'size': size},
        ),
        details: (file) async =>
            await _channel.invokeMapMethod<String, Object?>('details', {
              'path': file,
            }) ??
            {},
        space: _space,
        paired: _paired,
        onChanged: _onServerChanged,
      );
      _server = server;
      await server.start();
      _deviceName = name;
      await _refreshAddresses();
      await _channel.invokeMethod('startService');
      isSharing = true;
      // Reads the albums now, so that the PC does not wait for them later.
      _albums(tree, MediaKind.all).ignore();
      _addressTimer = Timer.periodic(
        const Duration(seconds: 15),
        (_) => _refreshAddresses(),
      );
    } catch (_) {
      await _stopEverything();
      error = 'Sharing could not start. Close and reopen the app, then retry.';
    } finally {
      isBusy = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    if (!isSharing) return;
    await _stopEverything();
    notifyListeners();
  }

  Future<void> _stopEverything() async {
    isSharing = false;
    _addressTimer?.cancel();
    _discovery.stop();
    addresses = [];
    final server = _server;
    await server?.stop();
    _server = null;
    await _channel.invokeMethod('stopService');
  }

  /// Follows the phone to another network or address while sharing.
  Future<void> _refreshAddresses() async {
    final List<NetworkInterface> interfaces;
    try {
      interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    } on SocketException {
      return;
    }
    final now = [
      for (final interface in interfaces)
        if (interface.name.startsWith(RegExp('wlan|ap|swlan|eth')))
          for (final address in interface.addresses) address.address,
    ];
    final server = _server;
    if (server == null || (listEquals(now, addresses) && isSharing)) return;
    addresses = now;
    _discovery.stop();
    await _discovery.start(
      id: _identity.fingerprint,
      name: _deviceName,
      port: server.port,
    );
    notifyListeners();
  }

  void _onServerChanged() {
    final server = _server;
    if (server != null && !listEquals(server.paired, _paired)) {
      _paired = [...server.paired];
      _save();
    }
    notifyListeners();
  }

  void openPairing() => _server?.openPairing();
  void acceptPairing() => _server?.acceptPairing();
  void declinePairing() => _server?.closePairing();

  void removePc(PairedPc pc) {
    if (_server case final server?) {
      server.removePc(pc);
    } else {
      _paired = _paired.where((other) => other != pc).toList();
      _save();
      notifyListeners();
    }
  }

  static Future<List<RemoteEntry>> _media(
    SharedTree tree,
    MediaFilter filter,
    int offset,
    int limit,
  ) async {
    final rows = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'media',
      {
        'kind': filter.kind.name,
        'album': filter.album,
        'oldestFirst': filter.oldestFirst,
        'from': filter.from?.millisecondsSinceEpoch,
        'offset': offset,
        'limit': limit,
      },
    );
    return Future.wait([
      for (final row in rows ?? <Map<Object?, Object?>>[])
        _mediaEntry(tree, row),
    ]);
  }

  static Future<Map<String, VolumeSpace>> _space() async {
    final volumes = await _channel.invokeMapMethod<String, List<Object?>>(
      'space',
    );
    return {
      for (final MapEntry(:key, :value) in (volumes ?? {}).entries)
        key: (total: value[0]! as int, free: value[1]! as int),
    };
  }

  static Future<List<Album>> _albums(SharedTree tree, MediaKind kind) async {
    final rows = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'albums',
      {'kind': kind.name},
    );
    return Future.wait([
      for (final row in rows ?? <Map<Object?, Object?>>[])
        _mediaEntry(tree, row['cover']! as Map<Object?, Object?>).then(
          (cover) => Album(
            id: row['id']! as String,
            name: row['name']! as String,
            count: row['count']! as int,
            cover: cover,
          ),
        ),
    ]);
  }

  static Future<RemoteEntry> _mediaEntry(
    SharedTree tree,
    Map<Object?, Object?> row,
  ) => indexedEntry(
    tree,
    row['path']! as String,
    taken: DateTime.fromMillisecondsSinceEpoch(row['taken']! as int),
    isVideo: row['video']! as bool,
  );
}
