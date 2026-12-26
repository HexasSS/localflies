import 'dart:io';

import 'models.dart';
import 'shared_tree.dart';

/// One row of Android's photo index. The index can be behind, so size and date
/// come from the file. A file that is gone keeps its place, with an empty path
/// that the PC leaves out: dropping the row would shift the pages that follow.
/// So does a file outside the shared storage, which still has its size.
Future<RemoteEntry> indexedEntry(
  SharedTree tree,
  String file, {
  required DateTime taken,
  required bool isVideo,
}) async {
  final stat = await File(file).stat();
  if (stat.type != FileSystemEntityType.file) {
    return const RemoteEntry(path: '', isFolder: false);
  }
  return RemoteEntry(
    path: tree.toRemote(file) ?? '',
    isFolder: false,
    size: stat.size,
    modified: stat.modified,
    taken: taken,
    isVideo: isVideo,
  );
}
