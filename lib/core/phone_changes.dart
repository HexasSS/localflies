import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'identity.dart';
import 'models.dart';
import 'shared_tree.dart';

class _NameTaken implements Exception {}

class _Upload {
  bool stopped = false;
  Future<void> writing = Future.value();
}

/// Whether the PC that asked may still change things. Asked before every item,
/// so removing the PC or stopping to share also stops a long change.
typedef StillAllowed = bool Function();

bool _always() => true;

/// Everything that changes files on the phone.
///
/// Nothing here overwrites or destroys a file, except [deleteForever], which
/// only reaches items that are already in the trash.
class PhoneChanges {
  PhoneChanges(this.tree, {this.onChanged});

  final SharedTree tree;

  /// Gets the absolute paths that appeared or disappeared, so that Android's
  /// photo index can follow.
  final void Function(List<String> paths)? onChanged;

  Future<void> _queue = Future.value();
  final _uploads = <String, _Upload>{};

  /// Why an upload was refused half way. The PC often sees only a closed
  /// connection, so it hears the reason when it asks how to continue.
  final _refused = <String, FriendlyException>{};

  /// Finished uploads by [UploadTarget.id]. When the last answer got lost, the
  /// PC asks again and must learn that the file is there already.
  final _finished = <String, String>{};

  /// Runs changes one after another, so that a check for a free name still
  /// holds when the name is used.
  Future<T> _alone<T>(Future<T> Function() work) {
    final result = _queue.then((_) => work());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<String> createFolder(String parent, String name) => _alone(() async {
    SharedTree.checkName(name);
    final target = await tree.resolveChild(parent, name);
    if (await _exists(target)) {
      throw const FriendlyException(
        'Something with that name is already there.',
        status: 409,
      );
    }
    await _friendly(() => Directory(target).create());
    return '$parent/$name';
  });

  Future<ChangeResult> rename(String path, String name) => _alone(
    () => _result(path, () async {
      SharedTree.checkName(name);
      final source = await _source(path);
      final parent = p.posix.dirname(path);
      final target = await tree.resolveChild(parent, name);
      // Changing only upper and lower case finds the file itself, because
      // Android's storage ignores case.
      if (await _exists(target) &&
          !await FileSystemEntity.identical(source, target)) {
        throw _NameTaken();
      }
      await _rename(source, target);
      return '$parent/$name';
    }),
  );

  Future<List<ChangeResult>> move(
    List<String> paths,
    String folder,
    Clash clash, {
    StillAllowed isAllowed = _always,
  }) => _each(paths, isAllowed, (path) async {
    final source = await _source(path);
    final name = p.basename(source);
    final target = await tree.resolveChild(folder, name);
    if (await FileSystemEntity.identical(
      p.dirname(source),
      p.dirname(target),
    )) {
      return path;
    }
    if (p.equals(source, p.dirname(target)) ||
        p.isWithin(source, p.dirname(target))) {
      throw const FriendlyException('A folder cannot be moved into itself.');
    }
    return _place(source, folder, name, clash);
  });

  /// Moves items to the trash. [versions] may hold the [RemoteEntry.version]
  /// the person saw for some paths. A file that changed since then is kept.
  /// [check] can refuse an item by throwing. It runs right before the item
  /// moves, when no other change can come in between.
  Future<List<ChangeResult>> trash(
    List<String> paths, {
    Map<String, String> versions = const {},
    Future<void> Function(String path)? check,
    StillAllowed isAllowed = _always,
  }) => _each(paths, isAllowed, (path) async {
    await check?.call(path);
    final source = await _source(path);
    if (versions[path] case final expected?) {
      final stat = await FileStat.stat(source);
      final now = '${stat.size}-${stat.modified.millisecondsSinceEpoch}';
      // Folders have no version. Their size and date say little.
      if (stat.type == FileSystemEntityType.file && now != expected) {
        throw const FriendlyException(
          'It changed since you last looked, so it was kept.',
        );
      }
    }
    await _toTrash(source, path);
    return null;
  });

  Future<List<TrashedItem>> listTrash() async {
    final items = <TrashedItem>[];
    for (final MapEntry(key: name, value: root) in tree.roots.entries) {
      final folder = Directory(p.join(root, trashFolder));
      if (!await folder.exists()) continue;
      await for (final slot in folder.list(followLinks: false)) {
        if (slot is! Directory) continue;
        final item = await _readSlot(name, slot.path);
        if (item != null) items.add(item);
      }
    }
    items.sort((a, b) => b.trashed.compareTo(a.trashed));
    return items;
  }

  /// Puts items back where they were. If the name is taken by now, the item
  /// gets a number and nothing is replaced.
  Future<List<ChangeResult>> restore(
    List<String> ids, {
    StillAllowed isAllowed = _always,
  }) => _each(ids, isAllowed, (id) async {
    final (item, slot) = await _slot(id);
    final folder = p.posix.dirname(item.original);
    await _recreateFolder(folder);
    final restored = await _place(
      p.join(slot, 'item', item.entry.name),
      folder,
      item.entry.name,
      Clash.keepBoth,
    );
    await Directory(slot).delete(recursive: true);
    return restored;
  });

  /// Cannot be undone. The PC must ask the person first.
  Future<List<ChangeResult>> deleteForever(
    List<String> ids, {
    StillAllowed isAllowed = _always,
  }) => _each(ids, isAllowed, (id) async {
    final (_, slot) = await _slot(id);
    // The note goes last, so that what is left after an interruption can
    // still be found and deleted.
    await Directory(p.join(slot, 'item')).delete(recursive: true);
    await Directory(slot).delete(recursive: true);
    return null;
  });

  Future<UploadStatus> uploadStatus(UploadTarget target) async {
    SharedTree.checkName(target.name);
    final wanted = await tree.resolveChild(target.folder, target.name);
    if (_refused.remove(target.id) case final reason?) throw reason;
    final part = File(await _partPath(target));
    return UploadStatus(
      offset: await part.exists() ? await part.length() : 0,
      isTaken: await _exists(wanted),
      finishedPath: _finished[target.id],
    );
  }

  /// Removes what arrived of an upload that the person cancelled.
  Future<void> discardUpload(UploadTarget target) async {
    final path = await _partPath(target);
    if (_uploads[path] case final upload?) {
      upload.stopped = true;
      await upload.writing;
    }
    final part = File(path);
    if (await part.exists()) await part.delete();
  }

  /// Receives a file from [offset] on. Returns its path once all of it is
  /// here, and throws a 409 when the name is taken and [clash] is [Clash.ask].
  Future<String> upload(
    UploadTarget target,
    int offset,
    Clash clash,
    Stream<List<int>> body, {
    StillAllowed isAllowed = _always,
  }) async {
    SharedTree.checkName(target.name);
    final wanted = await tree.resolveChild(target.folder, target.name);
    if (clash == Clash.ask && await _exists(wanted)) throw _taken;
    final path = await _partPath(target);

    // A dropped connection can linger here while the PC already tries again.
    // The newer request wins, after the older one's last write has landed.
    final previous = _uploads[path];
    if (previous != null) {
      previous.stopped = true;
      await previous.writing;
    }
    final upload = _uploads[path] = _Upload();
    try {
      await _friendly(() async {
        final part = File(path);
        final length = await part.exists() ? await part.length() : 0;
        if (offset != length || offset > target.size) {
          if (length > target.size) await part.delete();
          throw const FriendlyException(
            'The copy got out of step. Try again.',
            status: 416,
          );
        }
        await _receive(upload, part, offset, target.size, body);
        try {
          await part.setLastModified(target.modified);
        } on FileSystemException {
          // The date is nice to have. The content is already safe.
        }
      });
    } on FriendlyException catch (reason) {
      if (reason.status != 416) _remember(_refused, target.id, reason);
      rethrow;
    } finally {
      if (identical(_uploads[path], upload)) _uploads.remove(path);
    }
    return _alone(() async {
      if (_finished[target.id] case final path?) return path;
      if (!isAllowed()) {
        throw const FriendlyException('The phone stopped this change.');
      }
      try {
        final created = await _friendly(
          () => _place(path, target.folder, target.name, clash),
        );
        _remember(_finished, target.id, created);
        return created;
      } on _NameTaken {
        throw _taken;
      }
    });
  }

  /// Keeps the latest answers only.
  static void _remember<T>(Map<String, T> answers, String id, T answer) {
    if (answers.length >= 100) answers.remove(answers.keys.first);
    answers[id] = answer;
  }

  static const _taken = FriendlyException(
    'Something with that name is already there.',
    status: 409,
  );

  Future<void> _receive(
    _Upload upload,
    File part,
    int offset,
    int size,
    Stream<List<int>> body,
  ) async {
    final file = await part.open(mode: FileMode.append);
    var length = offset;
    try {
      await for (final chunk in body) {
        if (upload.stopped) throw const SocketException('Replaced');
        length += chunk.length;
        if (length > size) {
          throw const FriendlyException('The file changed while copying.');
        }
        await (upload.writing = file.writeFrom(chunk));
      }
      if (length != size) throw const SocketException('Copy was cut short');
      await file.flush();
    } finally {
      await file.close();
    }
  }

  Future<String> _partPath(UploadTarget target) async {
    final folder = p.dirname(
      await tree.resolveChild(target.folder, target.name),
    );
    final id = sha256Hex(
      utf8.encode(
        '${target.name}|${target.size}|'
        '${target.modified.millisecondsSinceEpoch}',
      ),
    ).substring(0, 16);
    return p.join(folder, '.localfiles-$id.part');
  }

  /// Finds something the PC wants to change, and refuses what must stay.
  Future<String> _source(String path) async {
    final parts = path.split('/');
    final isProtected =
        parts.length < 2 ||
        SharedTree.isInTrash(path) ||
        (parts.length <= 3 && parts[1].toLowerCase() == 'android');
    if (isProtected) {
      throw const FriendlyException('The phone needs this folder.');
    }
    final source = p.join(
      await tree.resolve(parts.take(parts.length - 1).join('/')),
      parts.last,
    );
    if (const {'', '.', '..'}.contains(parts.last) ||
        p.basename(source) != parts.last) {
      throw const FriendlyException('That path is not shared.', status: 403);
    }
    final type = await FileSystemEntity.type(source, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.directory) {
      throw const FriendlyException('It no longer exists on the phone.');
    }
    return source;
  }

  /// Moves [source] to [name] in [folder] and returns the new shared path.
  Future<String> _place(
    String source,
    String folder,
    String name,
    Clash clash,
  ) async {
    var target = await tree.resolveChild(folder, name);
    if (await _exists(target)) {
      switch (clash) {
        case Clash.ask || Clash.skip:
          throw _NameTaken();
        case Clash.keepBoth:
          target = await _freeName(target);
        case Clash.replace:
          // Android's storage ignores case, so the comparison does too.
          if (p.isWithin(target.toLowerCase(), source.toLowerCase())) {
            throw const FriendlyException(
              'A folder cannot be replaced by something inside it.',
            );
          }
          final old = '$folder/$name';
          final trashed = await _toTrash(await _source(old), old);
          try {
            await _rename(source, target);
          } catch (_) {
            // The old item only makes way for one that really arrives.
            await _rename(trashed, target);
            await Directory(p.dirname(p.dirname(trashed)))
                .delete(recursive: true);
            rethrow;
          }
          return old;
      }
    }
    await _rename(source, target);
    return '$folder/${p.basename(target)}';
  }

  /// Returns where the item is now.
  Future<String> _toTrash(String source, String remotePath) async {
    final root = await tree.resolve(remotePath.split('/').first);
    final trash = Directory(p.join(root, trashFolder));
    await trash.create();
    // Keeps trashed photos out of the phone's gallery.
    await File(p.join(trash.path, '.nomedia')).create();
    final slot = p.join(
      trash.path,
      sha256Hex(randomBytes(32)).substring(0, 24),
    );
    // The note is written before the move, so an item in the trash always
    // knows where it came from, even if the phone turns off in between.
    await Directory(p.join(slot, 'item')).create(recursive: true);
    final (size, files) = await _measure(source);
    await File(p.join(slot, 'info.json')).writeAsString(
      jsonEncode({
        'original': remotePath,
        'trashed': DateTime.now().millisecondsSinceEpoch,
        'size': size,
        'files': files,
      }),
      flush: true,
    );
    final trashed = p.join(slot, 'item', p.basename(source));
    try {
      await _rename(source, trashed);
      return trashed;
    } catch (_) {
      await Directory(slot).delete(recursive: true);
      rethrow;
    }
  }

  Future<(TrashedItem, String)> _slot(String id) async {
    if (RegExp(r'^[0-9a-f]{24}$').hasMatch(id)) {
      for (final MapEntry(key: name, value: root) in tree.roots.entries) {
        final slot = p.join(root, trashFolder, id);
        final item = await _readSlot(name, slot);
        if (item != null) return (item, slot);
      }
    }
    throw const FriendlyException('It is no longer in the trash.');
  }

  Future<TrashedItem?> _readSlot(String rootName, String slot) async {
    final List<FileSystemEntity> content;
    try {
      content = await Directory(p.join(slot, 'item'))
          .list(followLinks: false)
          .toList();
    } on FileSystemException {
      return null;
    }
    if (content.length != 1) return null;
    final item = content.single;
    final name = p.basename(item.path);
    final stat = await item.stat();
    var original = '$rootName/Restored from trash/$name';
    var trashed = stat.changed;
    int? size;
    int? files;
    try {
      final note = File(p.join(slot, 'info.json'));
      if (jsonDecode(await note.readAsString()) case {
        'original': final String path,
        'trashed': final int time,
        'size': final int bytes,
        'files': final int count,
      }) {
        original = path;
        trashed = DateTime.fromMillisecondsSinceEpoch(time);
        size = bytes;
        files = count;
      }
    } on FileSystemException {
      // The note is lost. The item must still be found, or it would use up
      // storage that nobody can free.
    } on FormatException {
      // Same.
    }
    if (size == null || files == null) {
      (size, files) = await _measure(item.path);
    }
    final id = p.basename(slot);
    return TrashedItem(
      id: id,
      original: original,
      trashed: trashed,
      fileCount: files,
      entry: RemoteEntry(
        path: '$rootName/$trashFolder/$id/item/$name',
        isFolder: item is Directory,
        size: size,
        modified: stat.modified,
      ),
    );
  }

  /// Makes the folder a restored item belongs in, if it is gone.
  Future<void> _recreateFolder(String remoteFolder) async {
    final parts = remoteFolder.split('/');
    for (var i = 1; i < parts.length; i++) {
      final path = await tree.resolveChild(parts.take(i).join('/'), parts[i]);
      if (!await _exists(path)) await Directory(path).create();
    }
  }

  Future<List<ChangeResult>> _each(
    List<String> items,
    StillAllowed isAllowed,
    Future<String?> Function(String) work,
  ) async => [
    // Each item waits its turn on its own, so a long list does not hold up
    // other changes.
    for (final item in items)
      await _alone(
        () => _result(item, () {
          if (!isAllowed()) {
            throw const FriendlyException('The phone stopped this change.');
          }
          return work(item);
        }),
      ),
  ];

  /// Turns what can go wrong with one item into its result.
  Future<ChangeResult> _result(
    String item,
    Future<String?> Function() work,
  ) async {
    try {
      return ChangeResult(item, newPath: await _friendly(work));
    } on _NameTaken {
      return ChangeResult(item, clash: true);
    } on FriendlyException catch (error) {
      return ChangeResult(item, error: error.message);
    }
  }

  static Future<T> _friendly<T>(Future<T> Function() work) async {
    try {
      return await work();
    } on FileSystemException catch (error) {
      throw switch (error.osError?.errorCode) {
        28 => const FriendlyException('The phone is full.', status: 507),
        18 => const FriendlyException(
          'Moving between the phone and a memory card is not possible yet.',
        ),
        _ => const FriendlyException('Android did not allow this change.'),
      };
    }
  }

  Future<void> _rename(String source, String target) async {
    if (await FileSystemEntity.isDirectory(source)) {
      await Directory(source).rename(target);
    } else {
      await File(source).rename(target);
    }
    onChanged?.call([source, target]);
  }

  static Future<bool> _exists(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  static Future<String> _freeName(String path) async {
    final isFolder = await FileSystemEntity.isDirectory(path);
    final extension = isFolder ? '' : p.extension(path);
    final base = path.substring(0, path.length - extension.length);
    for (var number = 1; ; number++) {
      final candidate = '$base ($number)$extension';
      if (!await _exists(candidate)) return candidate;
    }
  }

  /// Total size and number of files.
  static Future<(int, int)> _measure(String path) async {
    if (await FileSystemEntity.isFile(path)) {
      return (await File(path).length(), 1);
    }
    var size = 0;
    var files = 0;
    await for (final item in Directory(
      path,
    ).list(recursive: true, followLinks: false)) {
      if (item is! File) continue;
      size += await item.length();
      files++;
    }
    return (size, files);
  }
}

/// A file that is coming from the PC. Size and date tell versions apart, so an
/// interrupted copy only continues with the same content.
class UploadTarget {
  const UploadTarget({
    required this.id,
    required this.folder,
    required this.name,
    required this.size,
    required this.modified,
  });

  factory UploadTarget.fromQuery(Map<String, String> query) => UploadTarget(
    id: query['id'] ?? '',
    folder: query['folder'] ?? '',
    name: query['name'] ?? '',
    size: int.parse(query['size'] ?? ''),
    modified: DateTime.fromMillisecondsSinceEpoch(
      int.parse(query['modified'] ?? ''),
    ),
  );

  /// Names this one copy, so that copying the same file again later is new.
  final String id;
  final String folder;
  final String name;
  final int size;
  final DateTime modified;

  Map<String, String> toQuery() => {
    'id': id,
    'folder': folder,
    'name': name,
    'size': '$size',
    'modified': '${modified.millisecondsSinceEpoch}',
  };
}

class UploadStatus {
  const UploadStatus({
    required this.offset,
    required this.isTaken,
    this.finishedPath,
  });

  factory UploadStatus.fromJson(Map<String, dynamic> json) => UploadStatus(
    offset: json['offset'] as int,
    isTaken: json['taken'] as bool,
    finishedPath: json['finished'] as String?,
  );

  /// How much has already arrived.
  final int offset;
  final bool isTaken;

  /// Where the file is, if this very copy is complete.
  final String? finishedPath;

  Map<String, dynamic> toJson() => {
    'offset': offset,
    'taken': isTaken,
    'finished': ?finishedPath,
  };
}
