import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'identity.dart';
import 'models.dart';
import 'pc_client.dart';

enum Clash { replace, keepBoth, skip }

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
  final List<String> failed = [];
  int skipped = 0;
}

class CopyCancelled implements Exception {}

/// Copies files and folders from the phone. Data goes to a `.part` file that
/// is renamed only when complete, so a half-copied file never looks finished.
class Copier {
  Copier({
    required this.client,
    required this.onClash,
    this.onProgress,
    this.retryDelay = const Duration(seconds: 1),
  });

  static const _attempts = 6;

  final PcClient client;

  /// Asked before anything on the PC would be overwritten.
  final Future<Clash> Function(String existingPath) onClash;
  final void Function(CopyProgress)? onProgress;
  final Duration retryDelay;
  final progress = CopyProgress();
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  Future<CopyProgress> copy(List<RemoteEntry> items, String folder) async {
    final jobs = <(RemoteEntry, String)>[];
    for (final item in items) {
      await _collect(item, folder, jobs);
    }
    progress
      ..filesTotal = jobs.length
      ..bytesTotal = jobs.fold(0, (sum, job) => sum + job.$1.size);
    _report();
    for (final (entry, target) in jobs) {
      _checkCancelled();
      progress.current = entry.name;
      final before = progress.bytesDone;
      try {
        await _copyFile(entry, target);
        progress.filesDone++;
      } on CopyCancelled {
        rethrow;
      } on FriendlyException catch (error) {
        progress.failed.add('${entry.name}: ${error.message}');
        if (error.status == 401) rethrow;
      } on FileSystemException catch (error) {
        final reason = error.osError?.message ?? error.message;
        progress.failed.add('${entry.name}: $reason');
      }
      progress.bytesDone = before + entry.size;
      _report();
    }
    return progress;
  }

  Future<void> _collect(
    RemoteEntry entry,
    String folder,
    List<(RemoteEntry, String)> jobs,
  ) async {
    _checkCancelled();
    final target = p.join(folder, safeWindowsName(entry.name));
    if (!entry.isFolder) {
      jobs.add((entry, target));
      return;
    }
    final List<RemoteEntry> children;
    try {
      children = await client.list(entry.path);
      await Directory(target).create(recursive: true);
    } on FriendlyException catch (error) {
      if (error.status == 401) rethrow;
      progress.failed.add('${entry.name}: ${error.message}');
      return;
    }
    for (final child in children) {
      await _collect(child, target, jobs);
    }
  }

  Future<void> _copyFile(RemoteEntry entry, String wanted) async {
    var target = wanted;
    var replace = false;
    if (await _exists(target)) {
      switch (await onClash(target)) {
        case Clash.skip:
          progress.skipped++;
          return;
        case Clash.keepBoth:
          target = await _freeName(target);
        case Clash.replace:
          replace = true;
      }
    }
    final start = progress.bytesDone;
    File? part;
    for (var attempt = 1; ; attempt++) {
      try {
        part = await _fetch(entry, target, start);
        break;
      } on FriendlyException {
        rethrow;
      } on IOException catch (error) {
        // Wi-Fi dropped or the phone paused. Continue from what is on disk.
        if (error is FileSystemException) rethrow;
        if (attempt == _attempts) {
          throw const FriendlyException(
            'The connection was lost. Copy it again to continue.',
          );
        }
      } on TimeoutException {
        if (attempt == _attempts) {
          throw const FriendlyException(
            'The phone stopped answering. Copy it again to continue.',
          );
        }
      }
      _checkCancelled();
      await Future<void>.delayed(retryDelay * attempt);
    }
    if (!replace && await _exists(target)) target = await _freeName(target);
    await part.rename(target);
    if (entry.modified case final modified?) {
      try {
        await File(target).setLastModified(modified);
      } on FileSystemException {
        // The date is nice to have. The content is already safe.
      }
    }
  }

  Future<File> _fetch(RemoteEntry entry, String target, int start) async {
    // The part file's name carries the version it belongs to, so a copy can
    // continue after a restart but never mixes two versions of a file.
    final expected =
        '"${entry.size}-${entry.modified?.millisecondsSinceEpoch}"';
    final part = _partFile(target, entry.path, expected);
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
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        _checkCancelled();
        await file.writeFrom(chunk);
        written += chunk.length;
        progress.bytesDone = start + written;
        _report();
      }
      await file.flush();
    } finally {
      await file.close();
    }
    if (written != total) throw const SocketException('Copy was cut short');
    if (etag != expected) {
      // The file changed after it was listed. What arrived is complete, but
      // it must not be reused under the old version's name.
      final fresh = _partFile(target, entry.path, etag ?? randomToken(8));
      return part.rename(fresh.path);
    }
    return part;
  }

  File _partFile(String target, String remotePath, String version) {
    final id = sha256Hex(
      utf8.encode('${client.phone.fingerprint}|$remotePath|$version'),
    ).substring(0, 16);
    return File(p.join(p.dirname(target), '.localfiles-$id.part'));
  }

  static Future<bool> _exists(String path) async =>
      await FileSystemEntity.type(path) != FileSystemEntityType.notFound;

  static Future<String> _freeName(String path) async {
    final base = p.withoutExtension(path);
    final extension = p.extension(path);
    for (var number = 1; ; number++) {
      final candidate = '$base ($number)$extension';
      if (!await _exists(candidate)) return candidate;
    }
  }

  void _checkCancelled() {
    if (_cancelled) throw CopyCancelled();
  }

  void _report() => onProgress?.call(progress);
}
