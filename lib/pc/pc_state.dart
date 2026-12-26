import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/copier.dart';
import '../core/discovery.dart';
import '../core/models.dart';
import '../core/pc_client.dart';
import '../core/store.dart';

/// Words for the person, whatever went wrong.
String explain(Object error) => switch (error) {
  FriendlyException(:final message) => message,
  FileSystemException(:final osError, :final message) =>
    'The computer could not save the file: ${osError?.message ?? message}',
  IOException() || TimeoutException() =>
    'The phone is not answering. Check that sharing is on and that both '
        'devices use the same Wi-Fi.',
  _ => 'Something went wrong. Try again.',
};

/// The paired phone and the copy that is running.
class PcState extends ChangeNotifier {
  PcState(this._store, {this.findPort = discoveryPort});

  final JsonStore _store;
  final int findPort;
  PcClient? client;
  Copier? copier;
  Future<bool>? _relocating;

  Future<void> load() async {
    final saved = await _store.read();
    if (saved['phone'] case final Map<String, dynamic> phone) {
      client = PcClient(PairedPhone.fromJson(phone));
    }
  }

  Future<void> usePhone(PairedPhone phone) async {
    client?.close();
    client = PcClient(phone);
    notifyListeners();
    await _store.write({'phone': phone});
  }

  Future<void> forgetPhone() async {
    copier?.cancel();
    final old = client;
    client = null;
    notifyListeners();
    await _store.write({});
    try {
      await old?.unpair();
    } on Exception {
      // The phone is away. It can still be removed there by hand.
    } finally {
      old?.close();
    }
  }

  Future<List<FoundPhone>> search() => findPhones(port: findPort);

  /// Runs a request. If the phone does not answer, looks for it at a new
  /// address once, because routers hand out new ones.
  Future<T> ask<T>(Future<T> Function(PcClient) request) async {
    try {
      return await request(client!);
    } on Exception catch (error) {
      if (!isConnectionError(error)) rethrow;
      if (!await relocate() || client == null) rethrow;
      return request(client!);
    }
  }

  /// Looks for the phone again. True when it answered.
  Future<bool> relocate() =>
      _relocating ??= _relocate().whenComplete(() => _relocating = null);

  Future<bool> _relocate() async {
    final phone = client?.phone;
    if (phone == null) return false;
    for (final found in await search()) {
      if (found.id != phone.fingerprint) continue;
      if (client?.phone != phone) return client != null;
      // Replacing the client would cut off a copy that is running.
      if (found.host == phone.host && found.port == phone.port) return true;
      await usePhone(phone.at(found.host, found.port));
      return true;
    }
    return false;
  }

  Future<CopyProgress> copy(
    List<RemoteEntry> items,
    String folder,
    Future<Clash> Function(String) onClash,
  ) async {
    if (copier != null) throw StateError('A copy is already running');
    final phone = client!.phone.fingerprint;
    final running = copier = Copier(
      phoneId: phone,
      client: () => client,
      reconnect: relocate,
      onClash: onClash,
      onProgress: (_) => notifyListeners(),
    );
    notifyListeners();
    try {
      return await running.copy(items, folder);
    } finally {
      copier = null;
      notifyListeners();
    }
  }
}
