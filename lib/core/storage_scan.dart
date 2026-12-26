import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'background_job.dart';
import 'cleaning.dart';
import 'models.dart';
import 'shared_tree.dart';

/// What a file is, going by its extension.
enum FileKind {
  photo,
  video,
  audio,
  document,
  app,
  archive,
  other;

  static FileKind of(RemoteEntry file) {
    if (file.isMovie) return video;
    if (file.isPicture) return photo;
    final dot = file.name.lastIndexOf('.');
    if (dot < 0) return other;
    return switch (file.name.substring(dot + 1).toLowerCase()) {
      'mp3' ||
      'm4a' ||
      'aac' ||
      'ogg' ||
      'opus' ||
      'wav' ||
      'flac' ||
      'amr' => audio,
      'pdf' ||
      'doc' ||
      'docx' ||
      'xls' ||
      'xlsx' ||
      'ppt' ||
      'pptx' ||
      'txt' ||
      'csv' ||
      'epub' => document,
      'apk' || 'apks' || 'xapk' || 'apkm' || 'aab' => app,
      'zip' || 'rar' || '7z' || 'tar' || 'gz' || 'iso' => archive,
      _ => other,
    };
  }
}

/// How large a storage is, as Android reports it.
typedef VolumeSpace = ({int total, int free});

/// Everything inside a folder, including its subfolders.
class FolderTotal {
  FolderTotal({this.bytes = 0, this.files = 0, this.closed = false});

  factory FolderTotal.fromJson(Map<String, dynamic> json) =>
      FolderTotal(bytes: json['bytes'] as int, files: json['files'] as int);

  int bytes;
  int files;

  /// Android did not let the scan read this folder, so its size is unknown.
  bool closed;

  Map<String, dynamic> toJson() => {'bytes': bytes, 'files': files};
}

/// An item in a scanned folder. For a folder, [bytes] counts everything inside.
class StorageEntry {
  const StorageEntry({
    required this.entry,
    required this.bytes,
    required this.files,
    this.closed = false,
    this.unscanned = false,
  });

  factory StorageEntry.fromJson(Map<String, dynamic> json) => StorageEntry(
    entry: RemoteEntry.fromJson(json['entry'] as Map<String, dynamic>),
    bytes: json['bytes'] as int,
    files: json['files'] as int,
    closed: json['closed'] as bool? ?? false,
    unscanned: json['unscanned'] as bool? ?? false,
  );

  final RemoteEntry entry;
  final int bytes;
  final int files;

  /// Android keeps this folder closed, so [bytes] says nothing about it.
  final bool closed;

  /// This folder is newer than the last scan, so [bytes] is not known yet.
  final bool unscanned;

  bool get isSizeKnown => !closed && !unscanned;

  Map<String, dynamic> toJson() => {
    'entry': entry,
    'bytes': bytes,
    'files': files,
    if (closed) 'closed': true,
    if (unscanned) 'unscanned': true,
  };
}

enum ScanState { none, running, done, failed }

/// Where a scan stands, and once it is done, the totals.
class StorageStatus {
  const StorageStatus({
    required this.state,
    this.files = 0,
    this.bytes = 0,
    this.finished,
    this.volumes = const {},
    this.scanned = const {},
    this.trash = const {},
    this.kinds = const {},
  });

  factory StorageStatus.fromJson(Map<String, dynamic> json) => StorageStatus(
    state: ScanState.values.byName(json['state'] as String),
    files: json['files'] as int,
    bytes: json['bytes'] as int,
    finished: switch (json['finished']) {
      final int at => DateTime.fromMillisecondsSinceEpoch(at),
      _ => null,
    },
    volumes: {
      for (final MapEntry(:key, :value) in (json['volumes'] as Map).entries)
        key as String: (
          total: (value as Map)['total'] as int,
          free: value['free'] as int,
        ),
    },
    scanned: (json['scanned'] as Map).cast<String, int>(),
    trash: (json['trash'] as Map).cast<String, int>(),
    kinds: {
      for (final MapEntry(:key, :value) in (json['kinds'] as Map).entries)
        FileKind.values.byName(key as String): FolderTotal.fromJson(
          value as Map<String, dynamic>,
        ),
    },
  );

  final ScanState state;
  final int files;
  final int bytes;
  final DateTime? finished;

  /// By shared root name. Empty when Android did not report it.
  final Map<String, VolumeSpace> volumes;

  /// Bytes the last complete scan counted, by shared root name.
  final Map<String, int> scanned;

  /// Bytes in the app's own trash and unfinished copies, by shared root name.
  /// Not part of [scanned].
  final Map<String, int> trash;
  final Map<FileKind, FolderTotal> kinds;

  Map<String, dynamic> toJson() => {
    'state': state.name,
    'files': files,
    'bytes': bytes,
    if (finished != null) 'finished': finished!.millisecondsSinceEpoch,
    'volumes': {
      for (final MapEntry(:key, :value) in volumes.entries)
        key: {'total': value.total, 'free': value.free},
    },
    'scanned': scanned,
    'trash': trash,
    'kinds': {
      for (final MapEntry(:key, :value) in kinds.entries) key.name: value,
    },
  };
}

/// Whether something is there, by shared path, and in which order that changed.
typedef Changes = Map<String, ({int order, bool exists})>;

/// The outcome of one walk through the shared folders.
class ScanResult {
  ScanResult(
    this.folders,
    this.kinds,
    this.trash,
    this._largest,
    this._clean,
    this.sameSize,
  );

  /// By shared path.
  final Map<String, FolderTotal> folders;
  final Map<FileKind, FolderTotal> kinds;

  /// Bytes in the app's own hidden files, by shared root name.
  final Map<String, int> trash;
  final Map<FileKind, List<RemoteEntry>> _largest;

  /// Largest first.
  final Map<CleanGroup, List<RemoteEntry>> _clean;

  /// Files that may have the same content, because their size is the same.
  final List<List<RemoteEntry>> sameSize;

  /// What the app itself changed since the scan.
  Changes _changes = {};

  /// Files that another app changed or removed since the scan.
  final _outdated = <String>{};

  /// Leaves [file] out of [clean] from now on, as long as it is not put back.
  void drop(RemoteEntry file) => _outdated.add(file.path);

  bool _isThere(RemoteEntry file) {
    if (_changes.isEmpty) return true;
    // The last change counts, of the file or of a folder it is in. A file can
    // be put back into a folder that was deleted before.
    var last = (order: -1, exists: true);
    var path = file.path;
    while (true) {
      final change = _changes[path];
      if (change != null && change.order > last.order) last = change;
      final slash = path.lastIndexOf('/');
      if (slash < 0) return last.exists;
      path = path.substring(0, slash);
    }
  }

  /// The files of [group] that pass [filter] and are still there.
  Iterable<RemoteEntry> clean(CleanGroup group, CleanFilter filter) {
    final now = DateTime.now();
    return (_clean[group] ?? const <RemoteEntry>[]).where(
      (file) =>
          filter.matches(group, file, now) &&
          !_outdated.contains(file.path) &&
          _isThere(file),
    );
  }

  /// The largest files, largest first, of one kind or of all.
  List<RemoteEntry> largest(FileKind? kind) {
    if (kind != null) {
      return (_largest[kind] ?? const []).where(_isThere).toList();
    }
    final all = [for (final files in _largest.values) ...files]..sort(_bySize);
    return all.where(_isThere).take(StorageScanner.largestCount).toList();
  }
}

int _bySize(RemoteEntry a, RemoteEntry b) => b.size.compareTo(a.size);

/// Adds up the shared folders in the background. It only reads.
class StorageScanner {
  StorageScanner(this.roots);

  /// How many of the largest files are kept, in total and per kind.
  static const largestCount = 1000;

  /// Smaller files are not compared. They are many and free little space.
  static const smallestDuplicate = 100000;

  /// Display name to absolute folder path.
  final Map<String, String> roots;

  int files = 0;
  int bytes = 0;

  /// The last complete scan. Kept while a new one runs.
  ScanResult? result;

  /// Changes since the running scan began.
  final Changes _meanwhile = {};
  int _order = 0;

  late final _job = BackgroundJob<(int, int), ScanResult>(
    onProgress: (progress) {
      files = progress.$1;
      bytes = progress.$2;
    },
    onResult: (found) {
      result = found.._changes = {..._meanwhile};
      files = found.kinds.values.fold(0, (sum, kind) => sum + kind.files);
      bytes = found.kinds.values.fold(0, (sum, kind) => sum + kind.bytes);
    },
  );

  ScanState get state => _job.state;
  DateTime? get finished => _job.finished;
  Future<bool> get ended => _job.ended;

  /// Starts a scan, unless one is running.
  Future<void> start() async {
    if (state == ScanState.running) return;
    files = 0;
    bytes = 0;
    _meanwhile.clear();
    await _job.start(_scan, roots);
  }

  /// Tells the scan that the app changed something, so that files that are no
  /// longer there are not offered again. [path] is a shared path.
  void changed(String path, {required bool exists}) {
    final change = (order: _order++, exists: exists);
    _meanwhile[path] = change;
    result?._changes[path] = change;
    if (exists) result?._outdated.remove(path);
  }

  /// Stops a running scan. The result of an earlier one stays.
  void cancel() => _job.cancel();
}

void _scan((SendPort, Map<String, String>) job) {
  final (port, roots) = job;
  Isolate.exit(
    port,
    scanFolders(roots, onProgress: (files, bytes) => port.send((files, bytes))),
  );
}

/// Walks [roots] without following links. Blocks, so run it in an isolate.
ScanResult scanFolders(
  Map<String, String> roots, {
  void Function(int files, int bytes)? onProgress,
}) {
  final folders = <String, FolderTotal>{};
  final kinds = <FileKind, FolderTotal>{};
  final trash = <String, int>{};
  final largest = <FileKind, List<RemoteEntry>>{};
  final clean = <CleanGroup, List<RemoteEntry>>{};
  final bySize = <int, List<RemoteEntry>>{};
  final sinceReport = Stopwatch()..start();
  var files = 0;
  var bytes = 0;

  void addFile(String path, FileStat stat) {
    final entry = RemoteEntry(
      path: path,
      isFolder: false,
      size: stat.size,
      modified: stat.modified,
    );
    final kind = FileKind.of(entry);
    kinds.putIfAbsent(kind, FolderTotal.new)
      ..files += 1
      ..bytes += stat.size;
    final list = largest.putIfAbsent(kind, () => [])..add(entry);
    if (list.length >= 2 * StorageScanner.largestCount) _keepLargest(list);
    for (final group in cleanGroupsOf(entry, kind)) {
      clean.putIfAbsent(group, () => []).add(entry);
    }
    if (stat.size >= StorageScanner.smallestDuplicate && !isOffLimits(entry)) {
      bySize.putIfAbsent(stat.size, () => []).add(entry);
    }
    files++;
    bytes += stat.size;
    if (onProgress != null && sinceReport.elapsedMilliseconds > 200) {
      sinceReport.reset();
      onProgress(files, bytes);
    }
  }

  // The trash has its own place in the PC app, so its files are not offered
  // among the largest ones. It does take space until it is emptied.
  void addOwn(FileSystemEntity item, String path) {
    var size = 0;
    try {
      if (item is File) size = item.statSync().size;
      if (item is Directory) {
        for (final inside in item.listSync(
          recursive: true,
          followLinks: false,
        )) {
          if (inside is File) size += max(0, inside.statSync().size);
        }
      }
    } on FileSystemException {
      // It was emptied or finished while the scan ran.
    }
    final root = path.split('/').first;
    trash[root] = (trash[root] ?? 0) + max(0, size);
  }

  FolderTotal walk(Directory folder, String path) {
    final total = folders[path] = FolderTotal();
    final List<FileSystemEntity> items;
    try {
      items = folder.listSync(followLinks: false);
    } on FileSystemException {
      total.closed = true;
      return total;
    }
    for (final item in items) {
      final name = p.basename(item.path);
      final itemPath = '$path/$name';
      if (name.startsWith(ownPrefix)) {
        addOwn(item, path);
      } else if (item is Directory) {
        final inside = walk(item, itemPath);
        total
          ..bytes += inside.bytes
          ..files += inside.files;
      } else if (item is File) {
        final stat = item.statSync();
        // The file may have been removed since the folder was listed.
        if (stat.type != FileSystemEntityType.file) continue;
        addFile(itemPath, stat);
        total
          ..bytes += stat.size
          ..files += 1;
      }
    }
    return total;
  }

  for (final MapEntry(key: name, value: root) in roots.entries) {
    walk(Directory(root), name);
    // Android may show these as empty instead of refusing to open them.
    for (final private in ['Android/data', 'Android/obb']) {
      folders['$name/$private']?.closed = true;
    }
  }
  largest.values.forEach(_keepLargest);
  for (final files in clean.values) {
    files.sort(_bySize);
  }
  bySize.removeWhere((_, files) => files.length < 2);
  return ScanResult(
    folders,
    kinds,
    trash,
    largest,
    clean,
    bySize.values.toList(),
  );
}

void _keepLargest(List<RemoteEntry> files) {
  files.sort(_bySize);
  if (files.length > StorageScanner.largestCount) {
    files.length = StorageScanner.largestCount;
  }
}
