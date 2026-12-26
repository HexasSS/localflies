import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';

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

  Future<List<RemoteEntry>> list(String remotePath) async {
    final directory = Directory(await resolve(remotePath));
    final entries = <RemoteEntry>[];
    try {
      await for (final item in directory.list(followLinks: false)) {
        if (item is! File && item is! Directory) continue;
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
      if (p.isWithin(root, absolutePath)) {
        return p.posix.joinAll([
          name,
          ...p.split(p.relative(absolutePath, from: root)),
        ]);
      }
    }
    return null;
  }
}
