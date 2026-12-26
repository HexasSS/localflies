import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'background_job.dart';
import 'cleaning.dart';
import 'models.dart';
import 'shared_tree.dart';
import 'storage_scan.dart';

/// The SHA-256 of a file's content, or null when [stop] completed first. The
/// file is closed by the time this answers.
Future<String?> hashFile(String path, {Future<void>? stop}) async {
  final port = ReceivePort();
  await Isolate.spawn(_hashInIsolate, (
    port.sendPort,
    path,
  ), onError: port.sendPort);
  await for (final message in port) {
    switch (message) {
      case final SendPort control:
        unawaited(stop?.then((_) => control.send(null)));
      case final List<Object?> error:
        throw FileSystemException('${error.first}', path);
      default:
        return message as String?;
    }
  }
  return null;
}

Future<void> _hashInIsolate((SendPort, String) job) async {
  final (port, path) = job;
  final control = ReceivePort();
  port.send(control.sendPort);
  var isStopped = false;
  control.listen((_) => isStopped = true);
  Isolate.exit(port, await _hash(File(path), isStopped: () => isStopped));
}

Future<String?> _hash(
  File file, {
  void Function(int bytes)? onRead,
  bool Function()? isStopped,
}) async {
  Digest? digest;
  final input = sha256.startChunkedConversion(
    ChunkedConversionSink.withCallback((found) => digest = found.single),
  );
  await for (final chunk in file.openRead()) {
    if (isStopped?.call() ?? false) return null;
    input.add(chunk);
    onRead?.call(chunk.length);
  }
  input.close();
  return '$digest';
}

/// How far the search for duplicates is, and what it found.
class DuplicateStatus {
  const DuplicateStatus({
    required this.state,
    this.finished,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.groups = const [],
    required this.extra,
  });

  factory DuplicateStatus.fromJson(Map<String, dynamic> json) =>
      DuplicateStatus(
        state: ScanState.values.byName(json['state'] as String),
        finished: switch (json['finished']) {
          final int time => DateTime.fromMillisecondsSinceEpoch(time),
          _ => null,
        },
        bytesDone: json['bytesDone'] as int,
        bytesTotal: json['bytesTotal'] as int,
        groups: [
          for (final group in json['groups'] as List)
            [
              for (final file in group as List)
                RemoteEntry.fromJson(file as Map<String, dynamic>),
            ],
        ],
        extra: FolderTotal.fromJson(json['extra'] as Map<String, dynamic>),
      );

  /// How many groups are sent at most.
  static const mostGroups = 500;

  final ScanState state;
  final DateTime? finished;

  /// How much of the files that may be equal was read. The total is 0 while the
  /// scan before the search goes on.
  final int bytesDone;
  final int bytesTotal;

  /// Files with the same content, the ones that take the most space first. In
  /// each group, the file that is best kept comes first.
  final List<List<RemoteEntry>> groups;

  /// What could go in all groups together, also the ones that are not sent.
  final FolderTotal extra;

  Map<String, dynamic> toJson() => {
    'state': state.name,
    'finished': finished?.millisecondsSinceEpoch,
    'bytesDone': bytesDone,
    'bytesTotal': bytesTotal,
    'groups': groups,
    'extra': extra,
  };
}

/// Finds files with exactly the same content. It only reads.
class DuplicateFinder {
  DuplicateFinder(this.roots);

  /// Display name to absolute folder path.
  final Map<String, String> roots;

  int bytesDone = 0;
  int bytesTotal = 0;

  /// What the last complete search found.
  List<List<RemoteEntry>> groups = const [];

  late final _job = BackgroundJob<int, List<List<RemoteEntry>>>(
    onProgress: (bytes) => bytesDone = bytes,
    onResult: (found) => groups = found,
  );

  /// The scan that a search starts with is going on.
  bool _isScanning = false;
  int _run = 0;

  ScanState get state => _isScanning ? ScanState.running : _job.state;
  DateTime? get finished => _job.finished;

  /// Scans with [scanner], to know about new files too, and then compares the
  /// files that share their size. Does nothing while a search goes on.
  Future<void> start(StorageScanner scanner) async {
    if (state == ScanState.running) return;
    final run = ++_run;
    _isScanning = true;
    bytesDone = 0;
    bytesTotal = 0;
    await scanner.start();
    unawaited(_compareAfterScan(scanner, run));
  }

  Future<void> _compareAfterScan(StorageScanner scanner, int run) async {
    final isComplete = await scanner.ended;
    if (run != _run) return;
    _isScanning = false;
    if (!isComplete) {
      _job.state = ScanState.failed;
      return;
    }
    final sameSize = scanner.result!.sameSize;
    bytesTotal = sameSize.fold(
      0,
      (sum, files) => sum + files.length * files.first.size,
    );
    await _job.start(_find, (roots, sameSize));
  }

  /// Stops a search. A scan that goes on is left to end.
  void cancel() {
    _run++;
    _isScanning = false;
    _job.cancel();
  }
}

Future<void> _find(
  (SendPort, (Map<String, String>, List<List<RemoteEntry>>)) job,
) async {
  final (port, (roots, sameSize)) = job;
  final found = await findDuplicates(SharedTree(roots), sameSize, port.send);
  Isolate.exit(port, found);
}

/// Splits each group of files with one size into groups with one content.
Future<List<List<RemoteEntry>>> findDuplicates(
  SharedTree tree,
  List<List<RemoteEntry>> sameSize, [
  void Function(int bytes)? onProgress,
]) async {
  final sinceReport = Stopwatch()..start();
  final found = <List<RemoteEntry>>[];
  var finished = 0;
  for (final files in sameSize) {
    var read = 0;
    final size = files.first.size;
    // Most files that only share their size already differ at the start or the
    // end, so few are read completely.
    for (final alike in await _split(tree, files, _ends)) {
      found.addAll(
        await _split(
          tree,
          alike,
          (file) async => (await _hash(
            file,
            onRead: (bytes) {
              read += bytes;
              if (sinceReport.elapsedMilliseconds < 200) return;
              sinceReport.reset();
              onProgress?.call(finished + read);
            },
          ))!,
        ),
      );
    }
    finished += files.length * size;
  }
  for (final group in found) {
    group.sort(_bestKept);
  }
  int extra(List<RemoteEntry> group) => (group.length - 1) * group.first.size;
  return found..sort((a, b) => extra(b).compareTo(extra(a)));
}

/// The files that share a [fingerprint] with another one. Files that changed
/// since the scan or cannot be read are left out.
Future<List<List<RemoteEntry>>> _split(
  SharedTree tree,
  List<RemoteEntry> files,
  Future<String> Function(File) fingerprint,
) async {
  final groups = <String, List<RemoteEntry>>{};
  for (final entry in files) {
    try {
      final file = File(await tree.resolve(entry.path));
      final print = await fingerprint(file);
      // Checked last, so that a change while reading is noticed too.
      if (!await tree.isUnchanged(entry)) continue;
      (groups[print] ??= []).add(entry);
    } on FriendlyException {
      // Removed since the scan.
    } on FileSystemException {
      // Unreadable files are not known to be equal.
    }
  }
  return [
    for (final group in groups.values)
      if (group.length > 1) group,
  ];
}

Future<String> _ends(File file) async {
  const part = 1 << 16;
  final open = await file.open();
  try {
    final start = await open.read(part);
    await open.setPosition(max(0, await open.length() - part));
    return '${sha256.convert([...start, ...await open.read(part)])}';
  } finally {
    await open.close();
  }
}

/// Camera files first, then others, downloads and WhatsApp last. Of those, the
/// oldest is most likely the original.
int _bestKept(RemoteEntry a, RemoteEntry b) {
  int place(RemoteEntry file) => switch (foldersOf(file.path)) {
    final folders when isWhatsApp(folders) => 3,
    ['download' || 'downloads', ...] => 2,
    ['dcim', ...] => 0,
    _ => 1,
  };
  int time(RemoteEntry file) => file.modified?.millisecondsSinceEpoch ?? 0;
  for (final order in [
    place(a).compareTo(place(b)),
    time(a).compareTo(time(b)),
    a.path.length.compareTo(b.path.length),
  ]) {
    if (order != 0) return order;
  }
  return a.path.compareTo(b.path);
}
