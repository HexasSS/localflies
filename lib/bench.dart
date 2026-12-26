// Temporary: measures copying with each side in the main or its own isolate.
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/uploader.dart';

final lines = <String>[];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ColoredBox(color: Color(0xff336699)));
  await Future<void>.delayed(const Duration(seconds: 3));
  final temp = await Directory.systemTemp.createTemp('bench');
  try {
    final shared = Directory('${temp.path}/phone')..createSync();
    Directory('${shared.path}/up').createSync();
    Directory('${shared.path}/many').createSync();
    final random = Random(1);
    final data = Uint8List.fromList(
      List.generate(1000000, (_) => random.nextInt(256)),
    );
    final big = File('${shared.path}/big.bin').openSync(mode: FileMode.write);
    for (var i = 0; i < 30; i++) {
      big.writeFromSync(data);
    }
    big.closeSync();
    for (var i = 0; i < 40; i++) {
      File('${shared.path}/many/$i.jpg').writeAsBytesSync(data.sublist(0, 300000));
    }
    final here = await serve(shared.path);
    final port = ReceivePort();
    await Isolate.spawn(_serveIsolate, (port.sendPort, shared.path));
    final there = PairedPhone.fromJson(await port.first as Map<String, dynamic>);
    for (final (server, phone) in [('own', there), ('main', here)]) {
      for (final client in ['own', 'main']) {
        final out = Directory('${temp.path}/pc-$server-$client')..createSync();
        final json = phone.toJson();
        final path = out.path;
        final tag = 'server=$server client=$client';
        final result = client == 'own'
            ? await runOwn(json, path, tag)
            : await bench(json, path, tag);
        for (final line in result) {
          print('BENCH $line');
        }
        lines.addAll(result);
        out.deleteSync(recursive: true);
      }
    }
  } catch (error, stack) {
    lines.add('$error\n$stack');
    print('BENCH $error $stack');
  }
  if (Platform.environment['BENCH_OUT'] case final out?) {
    File(out).writeAsStringSync(lines.join('\n'));
  }
  print('BENCH END');
  temp.deleteSync(recursive: true);
  exit(0);
}

Future<List<String>> runOwn(Map<String, dynamic> json, String path, String tag) =>
    Isolate.run(() => bench(json, path, tag));

Future<void> _serveIsolate((SendPort, String) job) async =>
    job.$1.send((await serve(job.$2)).toJson());

Future<PairedPhone> serve(String shared) async {
  final server = PhoneServer(
    identity: Identity.generate(),
    deviceName: 'x',
    tree: SharedTree({'S': shared}),
    media: (_, _, _) async => [],
    albums: (_) async => [],
    thumbnail: (_, _) async => null,
  );
  await server.start(port: 0, address: InternetAddress.loopbackIPv4);
  server.openPairing();
  final attempt = await PairingAttempt.start(
    host: '127.0.0.1',
    port: server.port,
    pcName: 'b',
  );
  server.acceptPairing();
  return attempt.accepted;
}

Future<List<String>> bench(
  Map<String, dynamic> json,
  String out,
  String tag,
) async {
  final client = PcClient(PairedPhone.fromJson(json));
  final all = await client.list('S');
  final results = <String>[];
  Future<void> time(String name, int kb, Future<CopyProgress> Function() work) async {
    final watch = Stopwatch()..start();
    final result = await work();
    final speed = kb / watch.elapsedMilliseconds;
    results.add('$tag $name ${speed.toStringAsFixed(1)} MB/s ${result.failed}');
  }

  Copier copier() => Copier(
    phoneId: 'x',
    client: () => client,
    onClash: (_) async => Clash.keepBoth,
  );
  RemoteEntry named(String name) => all.firstWhere((e) => e.name == name);
  await time('download 30 MB', 30000, () => copier().copy([named('big.bin')], out));
  await time('download 40x0.3 MB', 12000, () => copier().copy([named('many')], out));
  await time(
    'upload 30 MB',
    30000,
    () => Uploader(
      client: () => client,
      onClash: (_) async => Clash.replace,
    ).copy(['$out/big.bin'], 'S/up'),
  );
  client.close();
  return results;
}
