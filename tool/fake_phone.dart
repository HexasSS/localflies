// Stands in for a phone so the PC app can be tried on one computer.
// Accepts every pairing request, so never use it on a network you don't trust.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:localfiles/core/discovery.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  final folder = Directory(arguments.single).absolute.path;
  final tree = SharedTree({'Internal storage': folder});
  late final PhoneServer server;
  server = PhoneServer(
    identity: Identity.generate(),
    deviceName: 'Fake phone',
    tree: tree,
    media: (filter, offset, limit) async {
      final from = filter.from;
      final found = (await scan(tree, folder)).where((entry) {
        if (filter.kind == MediaKind.photos && entry.isMovie) return false;
        if (filter.kind == MediaKind.videos && !entry.isMovie) return false;
        if (filter.album != null && p.dirname(entry.path) != filter.album) {
          return false;
        }
        return from == null ||
            entry.taken!.isBefore(from) != filter.oldestFirst;
      }).toList();
      final ordered = filter.oldestFirst ? found.reversed : found;
      return ordered.skip(offset).take(limit).toList();
    },
    albums: (kind) async {
      final albums = <String, List<RemoteEntry>>{};
      for (final entry in await scan(tree, folder)) {
        if (kind == MediaKind.photos && entry.isMovie) continue;
        if (kind == MediaKind.videos && !entry.isMovie) continue;
        (albums[p.dirname(entry.path)] ??= []).add(entry);
      }
      return [
        for (final MapEntry(key: path, value: entries) in albums.entries)
          Album(
            id: path,
            name: p.basename(path),
            count: entries.length,
            cover: entries.first,
          ),
      ];
    },
    // A whole video is no preview, and may not fit in memory.
    thumbnail: (file, size) async =>
        RemoteEntry(path: file, isFolder: false).isMovie
        ? null
        : await File(file).readAsBytes(),
    // Only reads the size of a PNG.
    details: (file) async {
      final bytes = await File(file).readAsBytes();
      if (bytes.length < 24 || bytes[1] != 0x50 || bytes[2] != 0x4e) return {};
      final header = ByteData.sublistView(bytes);
      return {'width': header.getUint32(16), 'height': header.getUint32(20)};
    },
    space: () async => {
      'Internal storage': (total: 16000000000, free: 2000000000),
    },
    onChanged: () {
      if (server.pairingRequest?.code case final code?) {
        stdout.writeln('Pairing code $code, accepted');
        scheduleMicrotask(server.acceptPairing);
      }
    },
  );
  await server.start(address: InternetAddress.loopbackIPv4);
  await DiscoveryResponder().start(
    id: server.identity.fingerprint,
    name: server.deviceName,
    port: server.port,
  );
  Timer.periodic(const Duration(seconds: 1), (_) {
    if (!server.isPairingOpen) server.openPairing();
  });
  stdout.writeln('Sharing $folder on 127.0.0.1:${server.port}');
}

/// Read again for every question, so that changes from the PC show.
Future<List<RemoteEntry>> scan(SharedTree tree, String folder) async {
  final media = <RemoteEntry>[];
  await for (final item in Directory(folder).list(recursive: true)) {
    if (item is! File || item.path.contains(trashFolder)) continue;
    final stat = await item.stat();
    final entry = RemoteEntry(
      path: tree.toRemote(item.path)!,
      isFolder: false,
      size: stat.size,
      modified: stat.modified,
      taken: stat.modified,
    );
    if (entry.isPicture || entry.isMovie) media.add(entry);
  }
  return media..sort((a, b) => b.taken!.compareTo(a.taken!));
}
