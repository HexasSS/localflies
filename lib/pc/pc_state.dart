import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/connection_retry.dart';
import '../core/copier.dart';
import '../core/discovery.dart';
import '../core/models.dart';
import '../core/pc_client.dart';
import '../core/store.dart';
import '../core/uploader.dart';
import 'backup_state.dart';
import 'windows_settings.dart';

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
  PcState(this._store, {this.findPort = discoveryPort, this.windows});

  final JsonStore _store;
  final int findPort;

  /// Null on anything but Windows.
  final WindowsSettings? windows;
  PcClient? client;
  RunningCopy? copier;
  late final backup = BackupState(this, _store.beside('backup.json'));

  /// Counts changes to the phone's files, so that views know to reload.
  final changes = ValueNotifier(0);
  Future<bool>? _relocating;

  Future<void> load() async {
    final saved = await _store.read();
    if (saved['phone'] case final Map<String, dynamic> phone) {
      client = PcClient(PairedPhone.fromJson(phone));
    }
    await backup.load();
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
    await backup.forgetPhone();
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

  /// Runs a request that changes files on the phone. It is sent only once: if
  /// the answer gets lost, the change may have happened, and sending it again
  /// could do something else.
  Future<T> change<T>(Future<T> Function(PcClient) request) async {
    // Finds the phone first if it moved to a new address.
    await ask((client) => client.list(''));
    try {
      return await request(client!);
    } on Exception catch (error) {
      if (!isConnectionError(error)) rethrow;
      throw const FriendlyException(
        'The connection was lost. Refresh to see whether the change was made.',
      );
    } finally {
      // Also after a failure, because part of the change may have happened.
      changes.value++;
    }
  }

  Future<CopyProgress> copy(
    List<RemoteEntry> items,
    String folder,
    Future<Clash> Function(String existingPath) onClash,
  ) {
    final copier = Copier(
      phoneId: client!.phone.fingerprint,
      client: () => client,
      reconnect: relocate,
      onClash: _inView(onClash),
      onProgress: _onProgress,
    );
    return _run(copier, () => copier.copy(items, folder));
  }

  /// Copies files here and moves the originals to the phone's trash, each only
  /// after its copy was proven identical. Nothing goes to the trash when the
  /// copy is cancelled or the connection is lost.
  Future<(CopyProgress, List<ChangeResult>)> copyThenTrash(
    List<RemoteEntry> files,
    String folder,
    Future<Clash> Function(String existingPath) onClash,
  ) async {
    final copier = Copier(
      phoneId: client!.phone.fingerprint,
      client: () => client,
      reconnect: relocate,
      onClash: _inView(onClash),
      verify: true,
      onProgress: _onProgress,
    );
    // Busy until the end, so that nothing else changes these files meanwhile.
    return _run(copier, () async {
      // An older phone app cannot check copies. Better to know that first.
      await ask((client) => client.checkCanHash());
      final result = await copier.copy(files, folder);
      final versions = copier.verified;
      if (versions.isEmpty) return (result, const <ChangeResult>[]);
      result.isTrashing = true;
      notifyListeners();
      final trashed = await change(
        (client) => client.trash(versions.keys.toList(), versions: versions),
      );
      return (result, trashed);
    });
  }

  /// Copies files and folders of this PC into a folder on the phone.
  Future<CopyProgress> copyToPhone(
    List<String> localPaths,
    String folder,
    Future<Clash> Function(String remotePath) onClash,
  ) {
    final uploader = Uploader(
      client: () => client,
      reconnect: relocate,
      onClash: _inView(onClash),
      onProgress: _onProgress,
    );
    return _run(
      uploader,
      () =>
          uploader.copy(localPaths, folder).whenComplete(() => changes.value++),
    );
  }

  /// A question must be seen: an unanswered one holds up the copy, and with it
  /// the backup.
  Future<Clash> Function(String) _inView(
    Future<Clash> Function(String) onClash,
  ) => (path) async {
    await windows?.show();
    return onClash(path);
  };

  final _sinceProgress = Stopwatch()..start();
  Object? _lastStep;

  /// Data arrives in thousands of small parts. Drawing the page for each of
  /// them would slow the copy down.
  void _onProgress(CopyProgress progress) {
    final step = (progress.current, progress.filesDone, progress.isChecking);
    if (step == _lastStep && _sinceProgress.elapsedMilliseconds < 100) return;
    _lastStep = step;
    _sinceProgress.reset();
    notifyListeners();
  }

  Future<T> _run<T>(RunningCopy running, Future<T> Function() work) async {
    if (copier != null) throw StateError('A copy is already running');
    copier = running;
    notifyListeners();
    try {
      return await work();
    } finally {
      copier = null;
      notifyListeners();
    }
  }
}
