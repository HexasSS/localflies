import 'dart:io';

import 'package:path/path.dart' as p;

import 'connection_retry.dart';
import 'copier.dart';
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
    final jobs = <(File, FileStat, String)>[];
    for (final path in localPaths) {
      await _collect(path, folder, jobs);
    }
    progress
      ..filesTotal = jobs.length
      ..bytesTotal = jobs.fold(0, (sum, job) => sum + job.$2.size);
    _report();
    for (final (file, stat, target) in jobs) {
      _connection.checkCancelled();
      final name = p.basename(file.path);
      progress.current = name;
      final before = progress.bytesDone;
      await progress.recordFailure(name, () => _copyFile(file, stat, target));
      progress.bytesDone = before + stat.size;
      _report();
    }
    return progress;
  }

  Future<void> _collect(
    String path,
    String folder,
    List<(File, FileStat, String)> jobs,
  ) async {
    _connection.checkCancelled();
    final name = p.basename(path);
    await progress.recordFailure(name, () async {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        jobs.add((File(path), await File(path).stat(), folder));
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
      }
    });
  }

  Future<void> _copyFile(File file, FileStat stat, String folder) async {
    final target = UploadTarget(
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
          final (offset, isTaken) = await client.uploadStatus(target);
          if (isTaken && clash == Clash.ask) {
            throw const FriendlyException('The name is taken.', status: 409);
          }
          // Only what reached the phone counts, not what was sent.
          if (offset > arrived) _connection.bytesMoved += offset - arrived;
          arrived = offset;
          var sent = offset;
          return client.upload(
            target,
            offset,
            clash,
            file.openRead(offset, target.size).map((chunk) {
              _connection.checkCancelled();
              sent += chunk.length;
              progress.bytesDone = start + sent;
              _report();
              return chunk;
            }),
          );
        });
        _written.add(created.toLowerCase());
        progress.filesDone++;
        return;
      } on CopyCancelled {
        await _discard(target);
        rethrow;
      } on FriendlyException catch (error) {
        if (error.status != 409) rethrow;
        clash = await onClash(remotePath);
        if (clash == Clash.skip || clash == Clash.ask) {
          if (arrived > 0) await _discard(target);
          progress.skipped++;
          progress.filesDone++;
          return;
        }
      }
    }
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
