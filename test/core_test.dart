import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/discovery.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pairing.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:path/path.dart' as p;

Matcher refusedWith(int status) =>
    throwsA(isA<FriendlyException>().having((e) => e.status, 'status', status));

/// Forwards connections and cuts the first [cuts] of them after
/// [bytesBeforeCut] bytes, like Wi-Fi that drops in the middle of a copy.
class FlakyProxy {
  FlakyProxy(this._server, this.cuts, this.bytesBeforeCut);

  static Future<FlakyProxy> start(int target, int cuts, int bytes) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = FlakyProxy(server, cuts, bytes);
    server.listen((client) async {
      final upstream = await Socket.connect('127.0.0.1', target);
      proxy.connections++;
      final cut = proxy.connections <= proxy.cuts;
      var sent = 0;
      void end() {
        client.destroy();
        upstream.destroy();
      }

      client.done.ignore();
      upstream.done.ignore();
      client.listen(upstream.add, onDone: end, onError: (_) => end());
      upstream.listen(
        (data) {
          sent += data.length;
          if (cut && sent > proxy.bytesBeforeCut) return end();
          client.add(data);
        },
        onDone: end,
        onError: (_) => end(),
      );
    });
    return proxy;
  }

  final ServerSocket _server;
  final int cuts;
  final int bytesBeforeCut;
  int connections = 0;
  int get port => _server.port;
  Future<void> stop() => _server.close();
}

void main() {
  late Directory temp;
  late Directory shared;
  late Directory pc;
  late PhoneServer server;
  final identity = Identity.generate();

  Future<PhoneServer> startServer([Identity? id]) async {
    final result = PhoneServer(
      identity: id ?? identity,
      deviceName: 'Test phone',
      tree: SharedTree({'Internal storage': shared.path}),
      media: (offset, limit) async => [],
      thumbnail: (file, size) async => Uint8List.fromList([1, 2, 3]),
    );
    await result.start(port: 0, address: InternetAddress.loopbackIPv4);
    return result;
  }

  Future<PairedPhone> pair(PhoneServer server) async {
    server.openPairing();
    final attempt = await PairingAttempt.start(
      host: '127.0.0.1',
      port: server.port,
      pcName: 'Test PC',
    );
    expect(attempt.code, server.pairingRequest!.code);
    server.acceptPairing();
    return attempt.accepted;
  }

  Copier copier(PcClient client, {Clash clash = Clash.skip}) => Copier(
    client: client,
    onClash: (_) async => clash,
    retryDelay: const Duration(milliseconds: 10),
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    shared = await Directory(p.join(temp.path, 'phone')).create();
    pc = await Directory(p.join(temp.path, 'pc')).create();
    await Directory(p.join(shared.path, 'DCIM', 'Camera'))
        .create(recursive: true);
    await File(p.join(shared.path, 'DCIM', 'Camera', 'a.jpg'))
        .writeAsString('photo');
    await File(p.join(temp.path, 'secret.txt')).writeAsString('secret');
    server = await startServer();
  });

  tearDown(() async {
    await server.stop();
    await temp.delete(recursive: true);
  });

  group('pairing', () {
    test('gives access and works for a second connection', () async {
      final phone = await pair(server);
      expect(phone.name, 'Test phone');
      final client = PcClient(phone);
      expect((await client.list('')).single.path, 'Internal storage');
      final files = await client.list('Internal storage/DCIM/Camera');
      expect(files.single.name, 'a.jpg');
      expect(files.single.size, 5);
      client.close();
    });

    test('is refused unless the phone opened it', () {
      expect(
        PairingAttempt.start(
          host: '127.0.0.1',
          port: server.port,
          pcName: 'PC',
        ),
        refusedWith(403),
      );
    });

    test('gives nothing when declined on the phone', () async {
      server.openPairing();
      final attempt = await PairingAttempt.start(
        host: '127.0.0.1',
        port: server.port,
        pcName: 'PC',
      );
      final result = expectLater(attempt.accepted, refusedWith(403));
      server.closePairing();
      await result;
      expect(server.paired, isEmpty);
    });

    test('cannot be accepted before the code is known', () async {
      server.openPairing();
      server.acceptPairing();
      expect(server.paired, isEmpty);
    });

    test('a different certificate changes the code', () {
      String code(String fingerprint) => pairingCode(
        phoneFingerprint: fingerprint,
        pcNonce: 'a',
        phoneNonce: 'b',
      );
      expect(code('real'), hasLength(6));
      expect(code('real'), isNot(code('impostor')));
    });

    test('a PC that changes its nonce after committing is refused', () async {
      server.openPairing();
      final http = HttpClient()..badCertificateCallback = (_, _, _) => true;
      Future<(int, Map<String, dynamic>)> post(String path, Object body) async {
        final request = await http.postUrl(
          Uri.parse('https://127.0.0.1:${server.port}$path'),
        );
        request.write(jsonEncode(body));
        final response = await request.close();
        return (
          response.statusCode,
          jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>,
        );
      }

      final (_, started) = await post('/v1/pair/start', {
        'commitment': pairingCommitment('first'),
        'name': 'PC',
      });
      final (status, _) = await post('/v1/pair/reveal', {
        'session': started['session'],
        'nonce': 'second',
      });
      expect(status, 403);
      expect(server.isPairingOpen, isFalse);
      http.close(force: true);
    });
  });

  group('access', () {
    test('an impostor with another certificate is refused', () async {
      final phone = await pair(server);
      final impostor = await startServer(Identity.generate());
      final client = PcClient(phone.at('127.0.0.1', impostor.port));
      await expectLater(client.list(''), throwsA(isA<FriendlyException>()));
      client.close();
      await impostor.stop();
    });

    test('a wrong token is refused everywhere', () async {
      final phone = await pair(server);
      final client = PcClient(
        PairedPhone(
          fingerprint: phone.fingerprint,
          name: '',
          token: 'wrong',
          host: phone.host,
          port: phone.port,
        ),
      );
      await expectLater(client.list(''), refusedWith(401));
      await expectLater(client.media(), refusedWith(401));
      await expectLater(client.thumbnail('x', 100), refusedWith(401));
      await expectLater(client.openFile('x'), refusedWith(401));
      client.close();
    });

    test('a removed PC loses access', () async {
      final client = PcClient(await pair(server));
      await client.list('');
      server.removePc(server.paired.single);
      await expectLater(client.list(''), refusedWith(401));
      client.close();
    });

    test('paths outside the shared folders are refused', () async {
      await Link(p.join(shared.path, 'link')).create(temp.path);
      final client = PcClient(await pair(server));
      for (final path in [
        'Internal storage/../secret.txt',
        'Internal storage/DCIM/../../secret.txt',
        'Internal storage/link/secret.txt',
        'Internal storage//etc/passwd',
        r'Internal storage\..\secret.txt',
        '/etc/passwd',
        'Other',
      ]) {
        await expectLater(client.openFile(path), refusedWith(403));
      }
      final names = (await client.list('Internal storage')).map((e) => e.name);
      expect(names, ['DCIM']);
      client.close();
    });
  });

  group('copying', () {
    late Uint8List big;
    late File bigFile;

    setUp(() async {
      final random = Random(1);
      big = Uint8List.fromList(
        List.generate(3000000, (_) => random.nextInt(256)),
      );
      bigFile = File(p.join(shared.path, 'big.bin'));
      await bigFile.writeAsBytes(big);
    });

    Future<RemoteEntry> bigEntry(PcClient client) async =>
        (await client.list('Internal storage'))
            .firstWhere((e) => e.name == 'big.bin');

    test('copies a folder with its contents and dates', () async {
      final client = PcClient(await pair(server));
      final dcim = (await client.list('Internal storage')).first;
      final result = await copier(client).copy([dcim], pc.path);
      final copy = File(p.join(pc.path, 'DCIM', 'Camera', 'a.jpg'));
      expect(await copy.readAsString(), 'photo');
      expect(result.failed, isEmpty);
      expect(result.filesDone, 1);
      client.close();
    });

    test('continues after the connection drops twice', () async {
      final phone = await pair(server);
      final proxy = await FlakyProxy.start(server.port, 2, 1000000);
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      direct.close();
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      final result = await copier(client).copy([entry], pc.path);
      expect(result.failed, isEmpty);
      expect(proxy.connections, 3);
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), big);
      expect(await pc.list().length, 1);
      client.close();
      await proxy.stop();
    });

    test('never presents a half copy as the file', () async {
      final phone = await pair(server);
      final proxy = await FlakyProxy.start(server.port, 100, 200000);
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      final result = await copier(client).copy([entry], pc.path);
      expect(result.failed, hasLength(1));
      expect(File(p.join(pc.path, 'big.bin')).existsSync(), isFalse);

      // Copying again later picks up the partial data.
      final second = await copier(direct).copy([entry], pc.path);
      expect(second.failed, isEmpty);
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), big);
      direct.close();
      client.close();
      await proxy.stop();
    });

    test('does not mix two versions of a file', () async {
      final phone = await pair(server);
      final proxy = await FlakyProxy.start(server.port, 100, 200000);
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      await copier(client).copy([entry], pc.path);
      final changed = Uint8List.fromList(big.reversed.toList());
      await bigFile.writeAsBytes(changed);
      await bigFile.setLastModified(DateTime(2030));
      await copier(direct).copy([entry], pc.path);
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), changed);
      direct.close();
      client.close();
      await proxy.stop();
    });

    test('never overwrites without being told to', () async {
      final client = PcClient(await pair(server));
      final entry = await bigEntry(client);
      final existing = File(p.join(pc.path, 'big.bin'));
      await existing.writeAsString('mine');

      final skipped = await copier(client).copy([entry], pc.path);
      expect(skipped.skipped, 1);
      expect(await existing.readAsString(), 'mine');

      await copier(client, clash: Clash.keepBoth).copy([entry], pc.path);
      expect(await existing.readAsString(), 'mine');
      final second = File(p.join(pc.path, 'big (1).bin'));
      expect(await second.readAsBytes(), big);

      await copier(client, clash: Clash.replace).copy([entry], pc.path);
      expect(await existing.readAsBytes(), big);
      client.close();
    });

    test('copies empty files', () async {
      await File(p.join(shared.path, 'empty')).create();
      final client = PcClient(await pair(server));
      final entry = (await client.list('Internal storage')).last;
      expect(entry.name, 'empty');
      final result = await copier(client).copy([entry], pc.path);
      expect(result.failed, isEmpty);
      expect(File(p.join(pc.path, 'empty')).lengthSync(), 0);
      client.close();
    });
  });

  test('file names are made safe for Windows', () {
    expect(safeWindowsName('a.jpg'), 'a.jpg');
    expect(safeWindowsName('12:30?.jpg'), '12_30_.jpg');
    expect(safeWindowsName(r'..\evil'), '.._evil');
    expect(safeWindowsName('..'), '_');
    expect(safeWindowsName('name. '), 'name');
    expect(safeWindowsName('con.txt'), '_con.txt');
    expect(safeWindowsName('CONTACT.txt'), 'CONTACT.txt');
  });

  test('a PC finds the phone on the network', () async {
    final responder = DiscoveryResponder();
    await responder.start(
      id: 'x',
      name: 'Phone',
      port: 1234,
      listenPort: 45999,
    );
    final phones = await findPhones(
      port: 45999,
      duration: const Duration(milliseconds: 600),
    );
    responder.stop();
    expect(phones.single.name, 'Phone');
    expect(phones.single.port, 1234);
  });
}
