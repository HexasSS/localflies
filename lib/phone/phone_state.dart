import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/discovery.dart';
import '../core/identity.dart';
import '../core/models.dart';
import '../core/phone_server.dart';
import '../core/shared_tree.dart';
import '../core/store.dart';

/// Runs the server on the phone and keeps what the screen shows.
class PhoneState extends ChangeNotifier {
  PhoneState(this._store);

  static const _channel = MethodChannel('localfiles/phone');

  final JsonStore _store;
  final _discovery = DiscoveryResponder();
  late Identity _identity;
  List<PairedPc> _paired = [];
  PhoneServer? _server;

  bool hasFileAccess = false;
  bool isBatteryUnrestricted = true;
  bool isBusy = false;
  String? error;
  List<String> addresses = [];

  bool get isSharing => _server != null;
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
    if (!hasFileAccess && isSharing) await stop();
    notifyListeners();
  }

  Future<void> askFileAccess() => _channel.invokeMethod('askFileAccess');
  Future<void> askBattery() => _channel.invokeMethod('askBatteryUnrestricted');

  Future<void> start() async {
    if (isBusy || isSharing) return;
    isBusy = true;
    error = null;
    notifyListeners();
    PhoneServer? server;
    try {
      final name = await _channel.invokeMethod<String>('deviceName') ?? 'Phone';
      final roots = await _channel.invokeMapMethod<String, String>('roots');
      final tree = SharedTree(roots ?? {});
      server = PhoneServer(
        identity: _identity,
        deviceName: name,
        tree: tree,
        media: (offset, limit) => _media(tree, offset, limit),
        thumbnail: (file, size) => _channel.invokeMethod<Uint8List>(
          'thumbnail',
          {'path': file, 'size': size},
        ),
        paired: _paired,
        onChanged: _onServerChanged,
      );
      await server.start();
      await _discovery.start(
        id: _identity.fingerprint,
        name: name,
        port: server.port,
      );
      await _channel.invokeMethod('startService');
      _server = server;
      addresses = [
        for (final interface in await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        ))
          if (interface.name.startsWith(RegExp('wlan|ap|swlan|eth')))
            for (final address in interface.addresses) address.address,
      ];
    } catch (_) {
      _discovery.stop();
      await server?.stop();
      error = 'Sharing could not start. Close and reopen the app, then retry.';
    } finally {
      isBusy = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    final server = _server;
    if (server == null) return;
    _server = null;
    _discovery.stop();
    await server.stop();
    await _channel.invokeMethod('stopService');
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
    int offset,
    int limit,
  ) async {
    final rows = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'media',
      {'offset': offset, 'limit': limit},
    );
    return Future.wait([
      for (final row in rows ?? <Map<Object?, Object?>>[])
        _mediaEntry(tree, row),
    ]);
  }

  /// Android's media index can be behind, so size and date come from the file.
  static Future<RemoteEntry> _mediaEntry(
    SharedTree tree,
    Map<Object?, Object?> row,
  ) async {
    final file = row['path']! as String;
    final stat = await File(file).stat();
    return RemoteEntry(
      path: tree.toRemote(file) ?? '',
      isFolder: false,
      size: stat.size,
      modified: stat.modified,
      taken: DateTime.fromMillisecondsSinceEpoch(row['taken']! as int),
      isVideo: row['video']! as bool,
    );
  }
}
