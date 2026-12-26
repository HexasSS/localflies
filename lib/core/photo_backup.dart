import 'dart:io';

import 'package:path/path.dart' as p;

import 'connection_retry.dart';
import 'copier.dart';
import 'models.dart';
import 'pc_client.dart';

/// Which version of each phone file was backed up, by its path on the phone.
class BackupHistory {
  BackupHistory([Map<String, String> versions = const {}]) {
    versions.forEach(add);
  }

  final _versions = <String, String>{};
  final _paths = <String, Set<String>>{};

  Map<String, String> get versions => _versions;

  bool contains(RemoteEntry entry) => _versions[entry.path] == entry.version;

  /// Where files with this size and date were when they were backed up.
  List<String> pathsOf(String version) => [...?_paths[version]];

  void add(String path, String version) {
    remove(path);
    _versions[path] = version;
    (_paths[version] ??= {}).add(path);
  }

  void remove(String path) {
    final version = _versions.remove(path);
    final paths = _paths[version]?..remove(path);
    if (paths?.isEmpty ?? false) _paths.remove(version);
  }
}

/// The backup cannot go on until the person does something.
class BackupBlocked extends FriendlyException {
  const BackupBlocked(super.message);
}

/// One round of backing up: finds photos and videos that are not in the
/// history and copies them. It only reads from the phone, and never replaces
/// or deletes a finished file on the PC.
class PhotoBackup {
  PhotoBackup({
    required this.phoneId,
    required this.client,
    required this.folder,
    required this.history,
    this.since,
    this.reconnect,
    this.isPaused,
    this.onProgress,
    this.pageSize = 200,
    this.retryDelay = const Duration(seconds: 1),
  }) : _connection = ConnectionRetry(
         client: client,
         reconnect: reconnect,
         delay: retryDelay,
       );

  final String phoneId;
  final PcClient? Function() client;
  final Future<void> Function()? reconnect;

  /// Each phone folder with photos gets a folder of its own in here.
  final String folder;
  final BackupHistory history;

  /// Leaves out what is older than this.
  final DateTime? since;

  /// While true, no next file is started.
  final bool Function()? isPaused;
  final void Function()? onProgress;
  final int pageSize;
  final Duration retryDelay;
  final ConnectionRetry _connection;
  Copier? _copier;

  /// True once the phone has answered.
  bool isConnected = false;
  int filesDone = 0;

  /// Null until it is known what to copy.
  int? filesTotal;
  int _bytesDone = 0;
  int bytesTotal = 0;
  String current = '';
  final failed = <String>[];

  int get bytesDone => _bytesDone + (_copier?.progress.bytesDone ?? 0);

  void cancel() {
    _connection.cancel();
    _copier?.cancel();
  }

  /// Looks at every photo when [full], and otherwise only at the newest ones,
  /// until a page has nothing new. Throws [ConnectionLostException] when the
  /// phone stays away. The next round then continues.
  Future<void> run({required bool full}) async {
    final files = await _findNew(full);
    filesTotal = files.length;
    bytesTotal = files.fold(0, (sum, file) => sum + file.size);
    onProgress?.call();
    for (final file in files) {
      while (isPaused?.call() ?? false) {
        _connection.checkCancelled();
        await Future<void>.delayed(retryDelay);
      }
      _connection.checkCancelled();
      current = file.name;
      onProgress?.call();
      await _backUp(file);
      _copier = null;
      _bytesDone += file.size;
      onProgress?.call();
    }
  }

  Future<List<RemoteEntry>> _findNew(bool full) async {
    final found = <String, RemoteEntry>{};
    final folders = <String, Set<String>?>{};
    for (var offset = 0; ; offset += pageSize) {
      final page = await _connection.run(
        (client) =>
            client.media(const MediaFilter(), offset: offset, limit: pageSize),
      );
      isConnected = true;
      onProgress?.call();
      var hasNew = false;
      for (final entry in page) {
        // The photo index still names files that are gone.
        if (entry.path.isEmpty || history.contains(entry)) continue;
        if (_isTooOld(entry)) continue;
        hasNew = true;
        if (await _wasMoved(entry, folders)) {
          history.add(entry.path, entry.version);
        } else {
          found[entry.path] = entry;
        }
      }
      if (page.length < pageSize || (!full && !hasNew)) break;
    }
    return found.values.toList();
  }

  bool _isTooOld(RemoteEntry entry) =>
      since != null && (entry.modified?.isBefore(since!) ?? false);

  /// Whether this is a file that was backed up under another path. Two photos
  /// can share a size and date, so the old path must be gone from the phone.
  Future<bool> _wasMoved(
    RemoteEntry entry,
    Map<String, Set<String>?> folders,
  ) async {
    for (final old in history.pathsOf(entry.version)) {
      final parent = p.posix.dirname(old);
      if (!folders.containsKey(parent)) {
        folders[parent] = await _pathsIn(parent);
      }
      if (folders[parent]?.contains(old) ?? true) continue;
      history.remove(old);
      return true;
    }
    return false;
  }

  /// Null when the phone does not say.
  Future<Set<String>?> _pathsIn(String folder) async {
    try {
      final entries = await _connection.run((client) => client.list(folder));
      return {for (final entry in entries) entry.path};
    } on FriendlyException catch (error) {
      if (error is ConnectionLostException || error.status == 401) rethrow;
      return error.status == 404 ? const {} : null;
    }
  }

  Future<void> _backUp(RemoteEntry entry) async {
    // Creating it again could fill the wrong disk when a drive is unplugged.
    if (!await Directory(folder).exists()) {
      throw BackupBlocked(
        'The backup folder $folder cannot be found. Connect its drive or '
        'choose another folder.',
      );
    }
    final album = p.posix.basename(p.posix.dirname(entry.path));
    final target = p.join(folder, safeWindowsName(album));
    try {
      if (!await _isThere(entry, p.join(target, safeWindowsName(entry.name)))) {
        await Directory(target).create();
        final copier = _copier = Copier(
          phoneId: phoneId,
          client: client,
          reconnect: reconnect,
          onClash: (_) async => Clash.keepBoth,
          refuseChanged: true,
          onProgress: (_) => onProgress?.call(),
          retryDelay: retryDelay,
        );
        final result = await copier.copy([entry], target);
        if (result.diskProblem case final problem?) throw problem;
        if (result.failed.isNotEmpty) {
          failed.addAll(result.failed);
          return;
        }
      }
    } on FileSystemException catch (error) {
      if (_isDiskFull(error)) {
        throw const BackupBlocked(
          'The disk with the backup folder is full. Free some space or choose '
          'another folder.',
        );
      }
      if (!await Directory(folder).exists()) return _backUp(entry);
      failed.add('${entry.name}: ${error.osError?.message ?? error.message}');
      return;
    }
    history.add(entry.path, entry.version);
    filesDone++;
  }

  /// Whether an earlier backup, whose history was lost, already put this file
  /// here. Copies keep the phone's date, and names that were taken got a
  /// number.
  static Future<bool> _isThere(RemoteEntry entry, String wanted) async {
    final modified = entry.modified;
    if (modified == null) return false;
    final base = p.withoutExtension(wanted);
    final extension = p.extension(wanted);
    var path = wanted;
    for (var number = 1; ; number++) {
      final stat = await FileStat.stat(path);
      if (stat.type == FileSystemEntityType.notFound) return false;
      // Some disks only keep every second second.
      if (stat.type == FileSystemEntityType.file &&
          stat.size == entry.size &&
          stat.modified.difference(modified).abs() <=
              const Duration(seconds: 2)) {
        return true;
      }
      path = '$base ($number)$extension';
    }
  }

  static bool _isDiskFull(FileSystemException error) =>
      (Platform.isWindows ? const [39, 112] : const [28]).contains(
        error.osError?.errorCode,
      );
}
