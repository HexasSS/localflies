// Stands in for a phone so the PC app can be tried on one computer.
// Accepts every pairing request, so never use it on a network you don't trust.
import 'dart:async';
import 'dart:io';

import 'package:localfiles/core/discovery.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';

Future<void> main(List<String> arguments) async {
  final folder = Directory(arguments.single).absolute.path;
  final tree = SharedTree({'Internal storage': folder});
  final media = <RemoteEntry>[];
  await for (final item in Directory(folder).list(recursive: true)) {
    if (item is! File) continue;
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
  media.sort((a, b) => b.taken!.compareTo(a.taken!));

  late final PhoneServer server;
  server = PhoneServer(
    identity: Identity.generate(),
    deviceName: 'Fake phone',
    tree: tree,
    media: (kind, offset, limit) async => media
        .where(
          (entry) => switch (kind) {
            MediaKind.all => true,
            MediaKind.photos => !entry.isMovie,
            MediaKind.videos => entry.isMovie,
          },
        )
        .skip(offset)
        .take(limit)
        .toList(),
    thumbnail: (file, size) => File(file).readAsBytes(),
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
