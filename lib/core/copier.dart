import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'connection_retry.dart';
import 'duplicates.dart';
import 'identity.dart';
import 'models.dart';
import 'pc_client.dart';

/// Turns a phone file name into one that Windows accepts and that cannot
/// point outside the chosen folder.
String safeWindowsName(String name) {
  var safe = name
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (safe.isEmpty) return '_';
  final reserved = RegExp(
    r'^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\.|$)',
    caseSensitive: false,
  );
  if (reserved.hasMatch(safe)) safe = '_$safe';
  return safe;
}

class CopyProgress {
  int filesDone = 0;
  int filesTotal = 0;
  int bytesDone = 0;
  int bytesTotal = 0;
  String current = '';

  /// The current file is complete and is being compared with the phone's.
  bool isChecking = false;

  /// Everything is copied, and the originals are going to the trash.
  bool isTrashing = false;
  final List<String> failed = [];

  /// The last problem with this computer's disk or folder.
  FileSystemException? diskProblem;
  int skipped = 0;

  /// Keeps going after a problem with one item, but not after one that would
  /// hit every other item too.
  Future<void> recordFailure(String name, Future<void> Function() work) async {
    try {
      await work();
    } on ConnectionLostException {
      rethrow;
    } on FriendlyException catch (error) {
      if (error.status == 401) rethrow;
      failed.add('$name: ${error.message}');
    } on FileSystemException catch (error) {
      diskProblem = error;
      failed.add('$name: ${error.osError?.message ?? error.message}');
    }
  }
}

/// A copy in either direction, for the progress bar.
abstract interface class RunningCopy {
  CopyProgress get progress;
  void cancel();
}

/// Copies files and folders from the phone. Data goes to a `.part` file that
/// is renamed only when complete, so a half-copied file never looks finished.
class Copier implements RunningCopy {
  Copier({
    required this.phoneId,
    required PcClient? Function() client,
    required this.onClash,
    this.refuseChanged = false,
    this.partPrefix = '.localfiles-',
    this.verify = false,
    Future<void> Function()? reconnect,
    this.onProgress,
    Duration retryDelay = const Duration(seconds: 1),
  }) : _connection = ConnectionRetry(
         client: client,
         reconnect: reconnect,
         delay: retryDelay,
       );

  final String phoneId;
  final ConnectionRetry _connection;

  /// Asked before anything on the PC would be overwritten.
  final Future<Clash> Function(String existingPath) onClash;
  final void Function(CopyProgress)? onProgress;

  /// Fails for a file that changed since it was listed, instead of copying the
  /// new version.
  final bool refuseChanged;

  /// How the names of unfinished files start.
  final String partPrefix;

  /// The unfinished file that was written last.
  File? lastPart;

  /// Compares each copy with the file on the phone before it gets its name.
  final bool verify;

  /// With [verify], the phone files whose copy is proven identical, as path and
  /// version.
  final verified = <String, String>{};

  @override
  final progress = CopyProgress();

  /// Files this copy wrote, in lower case because Windows ignores case. They
  /// are never replaced by a later item of the same copy.
  final _written = <String>{};

  @override
  void cancel() => _connection.cancel();

  /// Throws [ConnectionLostException] when the phone stays away. Copying the
  /// same items again then continues where this stopped.
  Future<CopyProgress> copy(List<RemoteEntry> items, String folder) async {
    final jobs = <(RemoteEntry, String)>[];
    // Search results can hold folders of the same name from different places.
    // Each gets a folder of its own here, under the same name every time, so
    // that copying again continues.
    final folders = <String>{};
    for (final item in items) {
      final wanted = p.join(folder, safeWindowsName(item.name));
      var target = wanted;
      if (item.isFolder) {
        for (var n = 1; !folders.add(target.toLowerCase()); n++) {
          target = '$wanted ($n)';
        }
      }
      await _collect(item, target, jobs);
    }
    progress
      ..filesTotal = jobs.length
      ..bytesTotal = jobs.fold(0, (sum, job) => sum + job.$1.size);
    _report();
    for (final (entry, target) in jobs) {
      _connection.checkCancelled();
      progress.current = entry.name;
      final before = progress.bytesDone;
      await progress.recordFailure(entry.name, () async {
        await _copyFile(entry, target);
        progress.filesDone++;
      });
      progress.bytesDone = before + entry.size;
      _report();
    }
    // Too late for a plain copy, but not for what follows a checked one.
    if (verify) _connection.checkCancelled();
    return progress;
  }

  Future<void> _collect(
    RemoteEntry entry,
    String target,
    List<(RemoteEntry, String)> jobs,
  ) async {
    _connection.checkCancelled();
    if (!entry.isFolder) {
      jobs.add((entry, target));
      return;
    }
    await progress.recordFailure(entry.name, () async {
      final children = await _connection.run(
        (client) => client.list(entry.path),
      );
      await Directory(target).create(recursive: true);
      for (final child in children) {
        final inside = p.join(target, safeWindowsName(child.name));
        await _collect(child, inside, jobs);
      }
    });
  }

  Future<void> _copyFile(RemoteEntry entry, String wanted) async {
    var target = wanted;
    var replace = false;
    if (verify && await _isAlreadyHere(entry, target)) return;
    if (_written.contains(target.toLowerCase())) {
      target = await _freeName(target);
    } else if (await _exists(target)) {
      switch (await onClash(target)) {
        case Clash.skip || Clash.ask:
          progress.skipped++;
          return;
        case Clash.keepBoth:
          target = await _freeName(target);
        case Clash.replace:
          replace = true;
      }
    }
    final start = progress.bytesDone;
    final part = await _connection.run(
      (client) => _fetch(client, entry, target, start),
    );
    final version = verify ? await _check(entry, part) : null;
    if (!replace && await _exists(target)) target = await _freeName(target);
    await part.rename(target);
    _written.add(target.toLowerCase());
    if (version != null) verified[entry.path] = version;
    if (entry.modified case final modified?) {
      try {
        await File(target).setLastModified(modified);
      } on FileSystemException {
        // The date is nice to have. The content is already safe.
      }
    }
  }

  /// Whether an earlier copy already put this file at [target], or next to it
  /// under a numbered name.
  Future<bool> _isAlreadyHere(RemoteEntry entry, String target) async {
    ({String sha256, String version})? there;
    await for (final path in _numbered(target)) {
      if (!await _exists(path)) return false;
      final file = File(path);
      if (_written.contains(path.toLowerCase()) ||
          await FileSystemEntity.type(path) != FileSystemEntityType.file ||
          await file.length() != entry.size) {
        continue;
      }
      final isSame = await _checking(() async {
        there ??= await _hashOnPhone(entry);
        final stop = _connection.whenCancelled;
        return await hashFile(path, stop: stop) == there!.sha256;
      });
      if (!isSame) continue;
      _written.add(path.toLowerCase());
      verified[entry.path] = there!.version;
      return true;
    }
    return false;
  }

  /// The version of the phone's file that [part] is identical to. Throws when
  /// it is not. Then only a lost connection leaves [part] behind, to continue
  /// with.
  Future<String> _check(RemoteEntry entry, File part) => _checking(() async {
    final stop = Completer<void>();
    // Both sides read at the same time.
    final here = hashFile(part.path, stop: stop.future)..ignore();
    try {
      final there = await _hashOnPhone(entry);
      final isSame = await Future.any([
        here.then((hash) => hash == there.sha256),
        _connection.whenCancelled.then<bool>((_) => throw CopyCancelled()),
      ]);
      if (isSame) return there.version;
      throw const FriendlyException(
        'The copy was not identical, so it was discarded. The file is still '
        'on the phone.',
      );
    } catch (error) {
      // Windows only deletes files that nobody reads. That also goes for a
      // later try, so reading ends here in any case.
      stop.complete();
      await here.then<void>((_) {}, onError: (Object _) {});
      if (error is! ConnectionLostException) await part.delete();
      rethrow;
    }
  });

  Future<({String sha256, String version})> _hashOnPhone(RemoteEntry entry) =>
      _connection.run(
        (client) => client.hash(entry.path, stop: _connection.whenCancelled),
      );

  Future<T> _checking<T>(Future<T> Function() work) async {
    progress.isChecking = true;
    _report();
    try {
      final result = await work();
      _connection.checkCancelled();
      return result;
    } finally {
      progress.isChecking = false;
    }
  }

  Future<File> _fetch(
    PcClient client,
    RemoteEntry entry,
    String target,
    int start,
  ) async {
    // The part file's name carries the version it belongs to, so a copy can
    // continue after a restart but never mixes two versions of a file.
    final expected =
        '"${entry.size}-${entry.modified?.millisecondsSinceEpoch}"';
    final part = lastPart = _partFile(target, entry.path, expected);
    var offset = await part.exists() ? await part.length() : 0;
    if (offset == entry.size && offset > 0) return part;
    if (offset > entry.size) offset = 0;

    final response = await client.openFile(
      entry.path,
      offset: offset,
      etag: expected,
    );
    if (response.statusCode != HttpStatus.partialContent) offset = 0;
    final total = offset + response.contentLength;
    final etag = response.headers.value(HttpHeaders.etagHeader);

    final file = await part.open(
      mode: offset > 0 ? FileMode.append : FileMode.write,
    );
    var written = offset;
    try {
      await for (final chunk in response.timeout(bodyTimeout)) {
        _connection.checkCancelled();
        await file.writeFrom(chunk);
        written += chunk.length;
        _connection.bytesMoved += chunk.length;
        progress.bytesDone = start + written;
        _report();
      }
      await file.flush();
    } finally {
      await file.close();
      // Nobody will continue a cancelled copy, so it must not take up space.
      if (_connection.isCancelled) await part.delete();
    }
    if (written != total) throw const SocketException('Copy was cut short');
    if (etag != expected) {
      if (refuseChanged) {
        await part.delete();
        throw const FriendlyException('It changed while it was copied.');
      }
      // The file changed after it was listed. What arrived is complete, but
      // it must not be reused under the old version's name.
      final fresh = _partFile(target, entry.path, etag ?? randomToken(8));
      return part.rename(fresh.path);
    }
    return part;
  }

  File _partFile(String target, String remotePath, String version) {
    final id = sha256Hex(utf8.encode('$phoneId|$remotePath|$version'))
        .substring(0, 16);
    return File(p.join(p.dirname(target), '$partPrefix$id.part'));
  }

  static Future<bool> _exists(String path) async =>
      await FileSystemEntity.type(path) != FileSystemEntityType.notFound;

  static Future<String> _freeName(String path) async {
    await for (final candidate in _numbered(path).skip(1)) {
      if (!await _exists(candidate)) return candidate;
    }
    throw StateError('Names never run out');
  }

  /// The path itself, then "name (1)", "name (2)" and so on.
  static Stream<String> _numbered(String path) async* {
    yield path;
    final base = p.withoutExtension(path);
    final extension = p.extension(path);
    for (var number = 1; ; number++) {
      yield '$base ($number)$extension';
    }
  }

  void _report() => onProgress?.call(progress);
}

/// Safe Windows names for files that go to one folder. A name that is already
/// used gets a number. Windows ignores case.
List<String> distinctNames(Iterable<String> names) {
  final used = <String>{};
  return [
    for (final name in names.map(safeWindowsName))
      [
        name,
        for (var i = 1; i <= used.length; i++)
          '${p.basenameWithoutExtension(name)} ($i)${p.extension(name)}',
      ].firstWhere((candidate) => used.add(candidate.toLowerCase())),
  ];
}
