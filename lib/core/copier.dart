import 'dart:async';
import 'dart:collection';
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

  /// Two files at once keep the connection busy while one of them is opened,
  /// saved or checked. More brought nothing.
  static const _filesAtOnce = 2;

  /// The files that are being copied, the one that began first in front.
  final _running = <_Running>[];

  /// The size of all files that are finished, skipped or failed.
  int _bytesFinished = 0;

  /// No other file is started after a problem that would hit all of them.
  bool _isStopped = false;

  /// Names this copy wrote or is about to, in lower case because Windows ignores
  /// case. They are never replaced by a later item of the same copy.
  final _taken = <String>{};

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
    final waiting = Queue.of(jobs);
    // Waits for all of them, also after an error, so that nothing is written
    // any more when this ends.
    await Future.wait([
      for (var i = 0; i < _filesAtOnce; i++) _copyWaiting(waiting),
    ]);
    // Too late for a plain copy, but not for what follows a checked one.
    if (verify) _connection.checkCancelled();
    return progress;
  }

  Future<void> _copyWaiting(Queue<(RemoteEntry, String)> waiting) async {
    try {
      while (waiting.isNotEmpty) {
        _connection.checkCancelled();
        final (entry, target) = waiting.removeFirst();
        // The same file twice would share its unfinished file.
        final same = _running
            .where((other) => other.entry.path == entry.path)
            .firstOrNull;
        if (same != null) await same.ended.future;
        // Another file may have found meanwhile that the phone is gone.
        if (_isStopped) return;
        final file = _Running(entry);
        _running.add(file);
        _report();
        try {
          await progress.recordFailure(entry.name, () async {
            await _copyFile(file, target);
            progress.filesDone++;
          });
        } finally {
          _running.remove(file);
          file.ended.complete();
        }
        _bytesFinished += entry.size;
        _report();
      }
    } catch (_) {
      _isStopped = true;
      waiting.clear();
      rethrow;
    }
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

  Future<void> _copyFile(_Running file, String wanted) async {
    final entry = file.entry;
    final place = await _alone(() => _choosePlace(file, wanted));
    if (place == null) return;
    var (target, :replace) = place;
    final part = await _connection.run(
      (client) => _fetch(client, file, target),
    );
    final version = verify ? await _check(file, part) : null;
    await _alone(() async {
      if (!replace && await _exists(target)) target = await _freeName(target);
      await part.rename(target);
      _taken.add(target.toLowerCase());
    });
    if (version != null) verified[entry.path] = version;
    if (entry.modified case final modified?) {
      try {
        await File(target).setLastModified(modified);
      } on FileSystemException {
        // The date is nice to have. The content is already safe.
      }
    }
  }

  /// Where to put a file, and whether it replaces what is there. Null when
  /// there is nothing to copy.
  Future<(String, {bool replace})?> _choosePlace(
    _Running file,
    String wanted,
  ) async {
    _connection.checkCancelled();
    if (verify && await _isAlreadyHere(file, wanted)) return null;
    var target = wanted;
    var replace = false;
    if (_taken.contains(target.toLowerCase())) {
      target = await _freeName(target);
    } else if (await _exists(target)) {
      switch (await onClash(target)) {
        case Clash.skip || Clash.ask:
          progress.skipped++;
          return null;
        case Clash.keepBoth:
          target = await _freeName(target);
        case Clash.replace:
          replace = true;
      }
    }
    _taken.add(target.toLowerCase());
    return (target, replace: replace);
  }

  Future<void> _lastAlone = Future.value();

  /// Runs [work] after all earlier work given to this, so that two files never
  /// choose the same name and the person gets one question at a time.
  Future<T> _alone<T>(Future<T> Function() work) {
    final result = _lastAlone.then((_) => work());
    _lastAlone = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  /// Whether an earlier copy already put this file at [target], or next to it
  /// under a numbered name.
  Future<bool> _isAlreadyHere(_Running running, String target) async {
    final entry = running.entry;
    ({String sha256, String version})? there;
    await for (final path in _numbered(target)) {
      if (_taken.contains(path.toLowerCase())) continue;
      if (!await _exists(path)) return false;
      final file = File(path);
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file ||
          await file.length() != entry.size) {
        continue;
      }
      final isSame = await _checking(running, () async {
        there ??= await _hashOnPhone(entry);
        final stop = _connection.whenCancelled;
        return await hashFile(path, stop: stop) == there!.sha256;
      });
      if (!isSame) continue;
      _taken.add(path.toLowerCase());
      verified[entry.path] = there!.version;
      return true;
    }
    return false;
  }

  /// The version of the phone's file that [part] is identical to. Throws when
  /// it is not. Then only a lost connection leaves [part] behind, to continue
  /// with.
  Future<String> _check(_Running file, File part) => _checking(file, () async {
    final stop = Completer<void>();
    // Both sides read at the same time.
    final here = hashFile(part.path, stop: stop.future)..ignore();
    try {
      final there = await _hashOnPhone(file.entry);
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

  Future<T> _checking<T>(_Running file, Future<T> Function() work) async {
    file.isChecking = true;
    _report();
    try {
      final result = await work();
      _connection.checkCancelled();
      return result;
    } finally {
      file.isChecking = false;
    }
  }

  Future<File> _fetch(PcClient client, _Running file, String target) async {
    final entry = file.entry;
    // The part file's name carries the version it belongs to, so a copy can
    // continue after a restart but never mixes two versions of a file.
    final expected =
        '"${entry.size}-${entry.modified?.millisecondsSinceEpoch}"';
    final part = lastPart = _partFile(target, entry.path, expected);
    var offset = await part.exists() ? await part.length() : 0;
    if (offset == entry.size && offset > 0) return part;
    if (offset > entry.size) offset = 0;

    final String? etag;
    try {
      etag = await client.transfer.download(
        entry.path,
        part,
        offset: offset,
        etag: expected,
        stop: _connection.whenCancelled,
        onMoved: (bytes, position) {
          _connection.bytesMoved += bytes;
          file.position = position;
          _report();
        },
      );
    } finally {
      // Nobody will continue a cancelled copy, so it must not take up space.
      if (_connection.isCancelled && await part.exists()) await part.delete();
    }
    // It can still have succeeded when the cancel came at the very end.
    _connection.checkCancelled();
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

  Future<String> _freeName(String path) async {
    await for (final candidate in _numbered(path).skip(1)) {
      if (!_taken.contains(candidate.toLowerCase()) &&
          !await _exists(candidate)) {
        return candidate;
      }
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

  void _report() {
    final first = _running.firstOrNull;
    if (first != null) progress.current = first.entry.name;
    progress.isChecking = first?.isChecking ?? false;
    progress.bytesDone = _running.fold(
      _bytesFinished,
      (sum, file) => sum + file.position,
    );
    onProgress?.call(progress);
  }
}

/// A file that is being copied.
class _Running {
  _Running(this.entry);

  final RemoteEntry entry;
  final ended = Completer<void>();

  /// How much of it is here.
  int position = 0;

  /// It is complete and being compared.
  bool isChecking = false;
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
