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

/// A phone folder that the person chose to back up.
class BackupAlbum {
  const BackupAlbum({required this.id, required this.path});

  BackupAlbum.of(Album album)
    : this(id: album.id, path: p.posix.dirname(album.cover.path));

  factory BackupAlbum.fromJson(Map<String, dynamic> json) =>
      BackupAlbum(id: json['id'] as String, path: json['path'] as String);

  /// The [Album.id].
  final String id;

  /// Where it is on the phone.
  final String path;

  String get name => p.posix.basename(path);

  Map<String, dynamic> toJson() => {'id': id, 'path': path};
}

/// Why a file is not in the backup.
class BackupFailure {
  const BackupFailure(this.version, this.message, {this.isTooLarge = false});

  /// The version of the phone's file that failed.
  final String version;
  final String message;

  /// The disk cannot hold a file of this size, however often it is tried.
  final bool isTooLarge;
}

/// The backup cannot go on until the person does something.
class BackupBlocked extends FriendlyException {
  const BackupBlocked(super.message);
}

/// Everything in the phone's photo index, to leave it out of a backup of only
/// new photos.
Future<BackupHistory> photosOnPhone(
  Future<List<RemoteEntry>> Function(int offset, int limit) read,
) async {
  const pageSize = 500;
  final found = BackupHistory();
  for (var offset = 0; ; offset += pageSize) {
    final page = await read(offset, pageSize);
    for (final entry in page) {
      if (entry.path.isNotEmpty) found.add(entry.path, entry.version);
    }
    if (page.length < pageSize) return found;
  }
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
    this.albums,
    BackupHistory? ignored,
    this.earlierFailures = const {},
    this.reconnect,
    this.isPaused,
    this.onProgress,
    this.pageSize = 200,
    this.retryDelay = const Duration(seconds: 1),
  }) : ignored = ignored ?? BackupHistory(),
       _connection = ConnectionRetry(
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

  /// Takes photos from these only, by [Album.id]. Null takes all.
  final Set<String>? albums;

  /// Files that the person did not want in the backup.
  final BackupHistory ignored;

  /// What failed before, by path on the phone. A quick look does not try these
  /// again, and a full one does not try files that are too large.
  final Map<String, BackupFailure> earlierFailures;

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
  final failed = <String, BackupFailure>{};

  /// Those of [albums] in which the phone has nothing. Null until it is known.
  Set<String>? missing;

  /// The paths on the phone of what this round put in the backup.
  final done = <String>{};

  int get bytesDone => _bytesDone + (_copier?.progress.bytesDone ?? 0);

  void cancel() {
    _connection.cancel();
    _copier?.cancel();
  }

  /// Looks at every photo when [full], and otherwise only at the newest ones of
  /// each album, until a page has nothing new. Throws [ConnectionLostException] when the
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
    // Whatever is unfinished now belongs to files that failed or are gone.
    if (full) await removeUnfinished(folder);
  }

  static const _partPrefix = '.localfiles-backup-';

  /// Removes what interrupted backups left in [folder]. Unfinished copies that
  /// the person started have other names and stay.
  static Future<void> removeUnfinished(String folder) async {
    try {
      await for (final album in Directory(folder).list(followLinks: false)) {
        if (album is! Directory) continue;
        await for (final item in album.list(followLinks: false)) {
          final name = p.basename(item.path);
          if (item is File &&
              name.startsWith(_partPrefix) &&
              name.endsWith('.part')) {
            await item.delete();
          }
        }
      }
    } on FileSystemException {
      // The drive may be gone. They only take up space.
    }
  }

  Future<List<RemoteEntry>> _findNew(bool full) async {
    final found = <String, RemoteEntry>{};
    final folders = <String, Set<String>?>{};
    for (final album in albums ?? const {null}) {
      await _findNewIn(album, full, found, folders);
    }
    if (albums case final albums? when full) {
      final there = await _connection.run(
        (client) => client.albums(MediaKind.all),
      );
      missing = albums.difference({for (final album in there) album.id});
    }
    return found.values.toList();
  }

  /// Each album is asked for by itself. In a list of everything, many new
  /// photos of other albums could hide a new one of this album.
  Future<void> _findNewIn(
    String? album,
    bool full,
    Map<String, RemoteEntry> found,
    Map<String, Set<String>?> folders,
  ) async {
    for (var offset = 0; ; offset += pageSize) {
      final page = await _connection.run(
        (client) => client.media(
          MediaFilter(album: album),
          offset: offset,
          limit: pageSize,
        ),
      );
      isConnected = true;
      onProgress?.call();
      var hasNew = false;
      for (final entry in page) {
        // The photo index still names files that are gone.
        if (entry.path.isEmpty ||
            history.contains(entry) ||
            ignored.contains(entry)) {
          continue;
        }
        final failure = earlierFailures[entry.path];
        if (failure != null &&
            failure.version == entry.version &&
            (!full || failure.isTooLarge)) {
          failed[entry.path] = failure;
          continue;
        }
        hasNew = true;
        if (!await _wasMoved(entry, history, folders) &&
            !await _wasMoved(entry, ignored, folders)) {
          found[entry.path] = entry;
        }
      }
      if (page.length < pageSize || (!full && !hasNew)) break;
    }
  }

  /// Whether [known] has this file under another path, and if so, updates it.
  /// Two photos can share a size and date, so the old path must be gone from
  /// the phone.
  Future<bool> _wasMoved(
    RemoteEntry entry,
    BackupHistory known,
    Map<String, Set<String>?> folders,
  ) async {
    for (final old in known.pathsOf(entry.version)) {
      final parent = p.posix.dirname(old);
      if (!folders.containsKey(parent)) {
        folders[parent] = await _pathsIn(parent);
      }
      if (folders[parent]?.contains(old) ?? true) continue;
      known
        ..remove(old)
        ..add(entry.path, entry.version);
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
    final target = _targetOf(entry, folder);
    try {
      if (!await hasCopy(entry, folder)) {
        await Directory(target).create();
        // From here on, cancelling goes through the copier.
        _connection.checkCancelled();
        final copier = _copier = Copier(
          phoneId: phoneId,
          client: client,
          reconnect: reconnect,
          onClash: (_) async => Clash.keepBoth,
          refuseChanged: true,
          partPrefix: _partPrefix,
          onProgress: (_) => onProgress?.call(),
          retryDelay: retryDelay,
        );
        final result = await copier.copy([entry], target);
        if (result.diskProblem case final problem?) throw problem;
        if (result.failed.isNotEmpty) {
          return _fail(entry, result.failed.single);
        }
      }
    } on FileSystemException catch (error) {
      if (_isDiskFull(error)) {
        final isTooLarge = await _hitFileLimit(entry);
        await removeUnfinished(folder);
        if (isTooLarge) {
          return _fail(
            entry,
            '${entry.name}: This disk cannot hold files over 4 GB.',
            isTooLarge: true,
          );
        }
        throw const BackupBlocked(
          'The disk with the backup folder is full. Free some space or choose '
          'another folder.',
        );
      }
      if (!await Directory(folder).exists()) return _backUp(entry);
      return _fail(
        entry,
        '${entry.name}: ${error.osError?.message ?? error.message}',
      );
    }
    history.add(entry.path, entry.version);
    done.add(entry.path);
    filesDone++;
  }

  void _fail(RemoteEntry entry, String message, {bool isTooLarge = false}) =>
      failed[entry.path] = BackupFailure(
        entry.version,
        message,
        isTooLarge: isTooLarge,
      );

  /// FAT32 holds files up to 4 GB, and Windows may call that a full disk. If
  /// the disk is full after all, the next file shows it.
  Future<bool> _hitFileLimit(RemoteEntry entry) async {
    const limit = 0xffffffff;
    final part = _copier?.lastPart;
    if (entry.size <= limit || part == null) return false;
    final stat = await part.stat();
    return stat.size <= limit && stat.size > limit - (1 << 20);
  }

  /// The folder for the copy of [entry].
  static String _targetOf(RemoteEntry entry, String folder) => p.join(
    folder,
    safeWindowsName(p.posix.basename(p.posix.dirname(entry.path))),
  );

  /// Whether the backup in [folder] has a file with the name, size and date of
  /// [entry] now, also when the history was lost. Copies keep the phone's date,
  /// and names that were taken got a number.
  static Future<bool> hasCopy(RemoteEntry entry, String folder) async {
    final modified = entry.modified;
    if (modified == null) return false;
    final wanted = p.join(
      _targetOf(entry, folder),
      safeWindowsName(entry.name),
    );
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
