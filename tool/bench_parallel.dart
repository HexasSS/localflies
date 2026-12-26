// Temporary: where the time of small files goes, and what copying several at
// once brings.
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';

Future<void> serve((SendPort, String) job) async {
  final server = PhoneServer(
    identity: Identity.generate(),
    deviceName: 'x',
    tree: SharedTree({'S': job.$2}),
    media: (_, _, _) async => [],
    albums: (_) async => [],
    thumbnail: (_, _) async => null,
  );
  await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  server.openPairing();
  final attempt = await PairingAttempt.start(host: '127.0.0.1', port: server.port, pcName: 'b');
  server.acceptPairing();
  job.$1.send((await attempt.accepted).toJson());
}

Future<void> main() async {
  final temp = await Directory.systemTemp.createTemp('bench');
  final shared = Directory('${temp.path}/phone')..createSync();
  for (final (name, count, size) in [('small', 60, 300000), ('photo', 40, 4000000)]) {
    Directory('${shared.path}/$name').createSync();
    for (var i = 0; i < count; i++) {
      File('${shared.path}/$name/$i.jpg').writeAsBytesSync(Uint8List(size)..fillRange(0, size, i));
    }
  }
  final port = ReceivePort();
  await Isolate.spawn(serve, (port.sendPort, shared.path));
  final client = PcClient(PairedPhone.fromJson(await port.first as Map<String, dynamic>));
  await client.list('');
  var run = 0;
  for (var round = 0; round < 3; round++) {
    for (final name in ['small', 'photo']) {
      final files = await client.list('S/$name');
      final total = files.fold(0, (sum, f) => sum + f.size);
      for (final lanes in [1, 2, 4]) {
        final out = Directory('${temp.path}/pc${run++}')..createSync();
        final watch = Stopwatch()..start();
        await Future.wait([
          for (var lane = 0; lane < lanes; lane++)
            Copier(phoneId: 'x', client: () => client, onClash: (_) async => Clash.skip)
                .copy([for (var i = lane; i < files.length; i += lanes) files[i]], out.path),
        ]);
        print('PAR $name lanes=$lanes ${(total / 1000 / watch.elapsedMilliseconds).toStringAsFixed(1)} MB/s ${out.listSync().length}');
        out.deleteSync(recursive: true);
      }
    }
  }
  // The steps of saving one small file.
  final data = Uint8List(300000);
  final steps = <String, int>{};
  for (var i = 0; i < 60; i++) {
    final watch = Stopwatch()..start();
    void mark(String step) {
      steps[step] = (steps[step] ?? 0) + watch.elapsedMicroseconds;
      watch.reset();
    }

    final file = await File('${temp.path}/$i.part').open(mode: FileMode.write);
    mark('open');
    await file.writeFrom(data);
    mark('write');
    await file.flush();
    mark('flush');
    await file.close();
    mark('close');
    final done = await File('${temp.path}/$i.part').rename('${temp.path}/$i.jpg');
    mark('rename');
    await done.setLastModified(DateTime(2020));
    mark('date');
  }
  print('PAR steps in ms per file: ${steps.map((k, v) => MapEntry(k, (v / 60000).toStringAsFixed(2)))}');
  temp.deleteSync(recursive: true);
  exit(0);
}
