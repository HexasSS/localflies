import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';

/// Marks the app's own files: the trash and unfinished copies.
const ownPrefix = '.localfiles-';

/// Deleted files wait here, in the storage they came from.
const trashFolder = '.localfiles-trash';

/// Maps the paths a PC may ask for onto real folders, and refuses anything
/// outside them.
class SharedTree {
  SharedTree(this.roots);

  /// Display name to absolute folder path.
  final Map<String, String> roots;

  List<RemoteEntry> listRoots() => [
    for (final name in roots.keys) RemoteEntry(path: name, isFolder: true),
  ];

  Future<String> resolve(String remotePath) async {
    final parts = remotePath.split('/');
    final root = roots[parts.first];
    final unsafe = parts.any(
      (part) =>
          part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.contains('\\') ||
          part.contains('\u0000'),
    );
    if (root == null || unsafe) {
      throw const FriendlyException('That path is not shared.', status: 403);
    }
    final String real;
    final String realRoot;
    try {
      realRoot = await Directory(root).resolveSymbolicLinks();
      real = await File(p.joinAll([root, ...parts.skip(1)]))
          .resolveSymbolicLinks();
    } on FileSystemException {
      throw const FriendlyException(
        'That file or folder no longer exists on the phone.',
        status: 404,
      );
    }
    if (real != realRoot && !p.isWithin(realRoot, real)) {
      throw const FriendlyException('That path is not shared.', status: 403);
    }
    return real;
  }

  /// Whether a file that was listed before is still there, as it was then.
  Future<bool> isUnchanged(RemoteEntry file) async {
    try {
      final stat = await FileStat.stat(await resolve(file.path));
      return stat.type == FileSystemEntityType.file &&
          stat.size == file.size &&
          stat.modified == file.modified;
    } on FriendlyException {
      return false;
    }
  }

  /// Where [name] is, or would be, inside [remoteFolder]. Unlike [resolve] it
  /// does not follow a link at the end, so changes hit the link's name only.
  Future<String> resolveChild(String remoteFolder, String name) async {
    final isUnsafe =
        const {'', '.', '..'}.contains(name) ||
        name.contains(RegExp(r'[/\\\x00]')) ||
        isInTrash(remoteFolder);
    if (isUnsafe) {
      throw const FriendlyException('That path is not shared.', status: 403);
    }
    final folder = await resolve(remoteFolder);
    if (!await FileSystemEntity.isDirectory(folder)) {
      throw const FriendlyException('That is not a folder.');
    }
    return p.join(folder, name);
  }

  /// Android's storage ignores case, so this does too.
  static bool isInTrash(String remotePath) =>
      remotePath.toLowerCase().split('/').contains(trashFolder);

  /// Refuses new names that Android's shared storage cannot hold.
  static void checkName(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.trim() != name ||
        name.toLowerCase().startsWith(ownPrefix) ||
        name.contains(RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]'))) {
      throw const FriendlyException(
        'That name cannot be used. Avoid these characters: '
        r'< > : " / \ | ? *',
      );
    }
    if (utf8.encode(name).length > 240) {
      throw const FriendlyException('That name is too long.');
    }
  }

  Future<List<RemoteEntry>> list(String remotePath) async {
    final directory = Directory(await resolve(remotePath));
    final entries = <RemoteEntry>[];
    try {
      await for (final item in directory.list(followLinks: false)) {
        if (item is! File && item is! Directory) continue;
        if (p.basename(item.path).startsWith(ownPrefix)) continue;
        final stat = await item.stat();
        if (stat.type == FileSystemEntityType.notFound) continue;
        entries.add(
          RemoteEntry(
            path: '$remotePath/${p.basename(item.path)}',
            isFolder: item is Directory,
            size: item is Directory ? 0 : stat.size,
            modified: stat.modified,
          ),
        );
      }
    } on FileSystemException {
      throw const FriendlyException(
        'Android does not allow this folder to be opened.',
        status: 403,
      );
    }
    entries.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  /// The shared path for an absolute one, or null when it is not shared.
  String? toRemote(String absolutePath) {
    for (final MapEntry(key: name, value: root) in roots.entries) {
      if (_below(root, absolutePath, name) case final path?) return path;
    }
    // [resolve] follows links, so its paths can start differently.
    for (final MapEntry(key: name, value: root) in roots.entries) {
      try {
        final realRoot = Directory(root).resolveSymbolicLinksSync();
        if (_below(realRoot, absolutePath, name) case final path?) return path;
      } on FileSystemException {
        // This storage was removed.
      }
    }
    return null;
  }

  static String? _below(String root, String path, String name) =>
      p.isWithin(root, path)
      ? p.posix.joinAll([name, ...p.split(p.relative(path, from: root))])
      : null;
}
