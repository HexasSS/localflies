import 'dart:io';

import 'package:path/path.dart' as p;

import 'connection_retry.dart';
import 'copier.dart';
import 'identity.dart';
import 'models.dart';
import 'pc_client.dart';
import 'phone_changes.dart';

/// Copies files and folders from the PC to a folder on the phone. Interrupted
/// files continue where they stopped.
class Uploader implements RunningCopy {
  Uploader({
    required PcClient? Function() client,
    required this.onClash,
    Future<void> Function()? reconnect,
    this.onProgress,
    Duration retryDelay = const Duration(seconds: 1),
  }) : _connection = ConnectionRetry(
         client: client,
         reconnect: reconnect,
         delay: retryDelay,
       );

  final ConnectionRetry _connection;

  /// Asked when the phone already has a file with this name.
  final Future<Clash> Function(String remotePath) onClash;
  final void Function(CopyProgress)? onProgress;
  @override
  final progress = CopyProgress();

  /// Files this copy created. A later item with the same name is numbered, so
  /// "replace all" never replaces them.
  final _written = <String>{};

  @override
  void cancel() => _connection.cancel();

  Future<CopyProgress> copy(List<String> localPaths, String folder) async {
    final jobs = <(File, int, String)>[];
    for (final path in localPaths) {
      await _collect(path, folder, jobs);
    }
    progress
      ..filesTotal = jobs.length
      ..bytesTotal = jobs.fold(0, (sum, job) => sum + job.$2);
    _report();
    for (final (file, size, target) in jobs) {
      _connection.checkCancelled();
      final name = p.basename(file.path);
      progress.current = name;
      final before = progress.bytesDone;
      await progress.recordFailure(name, () => _copyFile(file, target));
      progress.bytesDone = before + size;
      _report();
    }
    return progress;
  }

  Future<void> _collect(
    String path,
    String folder,
    List<(File, int, String)> jobs,
  ) async {
    _connection.checkCancelled();
    final name = p.basename(path);
    await progress.recordFailure(name, () async {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        jobs.add((File(path), await File(path).length(), folder));
      } else if (type == FileSystemEntityType.directory) {
        final children = await Directory(path)
            .list(followLinks: false)
            .toList();
        try {
          await _connection.run((client) => client.createFolder(folder, name));
        } on FriendlyException catch (error) {
          // The folder is already there: add to it.
          if (error.status != 409) rethrow;
        }
        for (final child in children) {
          await _collect(child.path, '$folder/$name', jobs);
        }
      } else {
        throw FriendlyException(
          type == FileSystemEntityType.link
              ? 'Links are not copied.'
              : 'It no longer exists on this computer.',
        );
      }
    });
  }

  Future<void> _copyFile(File file, String folder) async {
    // Read again now, because a long copy may reach this file much later.
    final stat = await file.stat();
    final target = UploadTarget(
      id: randomToken(12),
      folder: folder,
      name: p.basename(file.path),
      size: stat.size,
      modified: stat.modified,
    );
    final remotePath = '$folder/${target.name}';
    var clash = _written.contains(remotePath.toLowerCase())
        ? Clash.keepBoth
        : Clash.ask;
    final start = progress.bytesDone;
    var arrived = 0;
    while (true) {
      try {
        final created = await _connection.run((client) async {
          final status = await client.uploadStatus(target);
          // The phone had it all, and only its answer got lost.
          if (status.finishedPath case final path?) return path;
          if (status.isTaken && clash == Clash.ask) {
            throw const FriendlyException('The name is taken.', status: 409);
          }
          final offset = status.offset;
          // Only what reached the phone counts, not what was sent.
          if (offset > arrived) _connection.bytesMoved += offset - arrived;
          arrived = offset;
          return client.upload(
            target,
            offset,
            clash,
            _content(file, target, offset, start),
          );
        });
        _written.add(created.toLowerCase());
        progress.filesDone++;
        return;
      } on ConnectionLostException {
        rethrow; // What arrived stays, so that the copy can continue.
      } on FriendlyException catch (error) {
        if (error.status == 409) {
          clash = await onClash(remotePath);
          if (clash == Clash.replace || clash == Clash.keepBoth) continue;
          progress.skipped++;
          progress.filesDone++;
          await _discard(target);
          return;
        }
        await _discard(target);
        rethrow;
      } catch (_) {
        await _discard(target);
        rethrow;
      }
    }
  }

  /// The rest of a file. Fails before the last piece if the file is no longer
  /// the one that was announced, so the phone never completes a mixed file.
  Stream<List<int>> _content(
    File file,
    UploadTarget target,
    int offset,
    int start,
  ) async* {
    const changed = FriendlyException(
      'The file changed while it was being copied. Copy it again.',
    );
    Future<void> check() async {
      final now = await file.stat();
      if (now.size != target.size || now.modified != target.modified) {
        throw changed;
      }
    }

    await check();
    var sent = offset;
    await for (final chunk in file.openRead(offset, target.size)) {
      _connection.checkCancelled();
      sent += chunk.length;
      if (sent >= target.size) await check();
      yield chunk;
      progress.bytesDone = start + sent;
      _report();
    }
    if (sent != target.size) throw changed;
  }

  /// Nobody will continue this file, so it must not take up space on the phone.
  Future<void> _discard(UploadTarget target) async {
    try {
      await _connection.client()?.discardUpload(target);
    } on Exception {
      // The phone is away, so the leftover stays until this file is sent again.
    }
  }

  void _report() => onProgress?.call(progress);
}
