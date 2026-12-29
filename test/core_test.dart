import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/client_isolate.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/discovery.dart';
import 'package:localfiles/core/file_reader.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pairing.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/video_relay.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

Matcher refusedWith(int status) =>
    throwsA(isA<FriendlyException>().having((e) => e.status, 'status', status));

void main() {
  late Directory temp;
  late Directory shared;
  late Directory pc;
  late PhoneServer server;
  final filters = <MediaFilter>[];
  final identity = Identity.generate();

  Future<PhoneServer> startServer([Identity? id]) async {
    final result = PhoneServer(
      identity: id ?? identity,
      deviceName: 'Test phone',
      tree: SharedTree({'Internal storage': shared.path}),
      albums: (_) async => [],
      media: (filter, offset, limit) async {
        filters.add(filter);
        final kind = filter.kind;
        return [
          if (kind != MediaKind.videos)
            const RemoteEntry(path: 'p.jpg', isFolder: false),
          if (kind != MediaKind.photos)
            const RemoteEntry(path: 'v.mp4', isFolder: false, isVideo: true),
        ];
      },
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
    phoneId: client.phone.fingerprint,
    client: () => client,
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

    test('drops a key that the PC never collects', () async {
      await server.stop();
      server = PhoneServer(
        identity: identity,
        deviceName: 'Test phone',
        tree: SharedTree({}),
        media: (_, _, _) async => [],
        albums: (_) async => [],
        thumbnail: (_, _) async => null,
        collectWindow: const Duration(milliseconds: 50),
      );
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      server.openPairing();
      final attempt = await PairingAttempt.start(
        host: '127.0.0.1',
        port: server.port,
        pcName: 'PC',
      );
      server.acceptPairing();
      expect(server.paired, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(server.paired, isEmpty);
      attempt.cancel();
    });

    test('pairing again replaces the old key', () async {
      final old = PcClient(await pair(server));
      final current = PcClient(await pair(server));
      expect(server.paired, hasLength(1));
      await expectLater(old.list(''), refusedWith(401));
      await current.unpair();
      expect(server.paired, isEmpty);
      old.close();
      current.close();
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

    test('a PC that abandons its attempt gets no second one', () async {
      server.openPairing();
      final http = HttpClient()..badCertificateCallback = (_, _, _) => true;
      Future<int> start() async {
        final request = await http.postUrl(
          Uri.parse('https://127.0.0.1:${server.port}/v1/pair/start'),
        );
        request.write(
          jsonEncode({'commitment': pairingCommitment('x'), 'name': 'PC'}),
        );
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }

      expect(await start(), 200);
      await Future<void>.delayed(
        PhoneServer.revealWindow + const Duration(seconds: 1),
      );
      expect(server.isPairingOpen, isFalse);
      expect(await start(), 403);
      http.close(force: true);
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
      await expectLater(
        client.list(''),
        throwsA(isA<ConnectionLostException>()),
      );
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
      await expectLater(client.media(const MediaFilter()), refusedWith(401));
      await expectLater(client.thumbnail('x', 100), refusedWith(401));
      await expectLater(client.details('x'), refusedWith(401));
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

    test('survives more drops than retries while data arrives', () async {
      final phone = await pair(server);
      final proxy = await FlakyProxy.start(server.port, 10, 200000);
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      final result = await copier(client).copy([entry], pc.path);
      expect(result.failed, isEmpty);
      expect(proxy.connections, greaterThan(10));
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), big);
      direct.close();
      client.close();
      await proxy.stop();
    });

    Future<RemoteEntry> copyHalf(PairedPhone phone) async {
      final proxy = await FlakyProxy.start(server.port, 1, 1000000)
        ..deadAfter = 1;
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      await expectLater(
        copier(client).copy([entry, entry, entry], pc.path),
        throwsA(isA<ConnectionLostException>()),
      );
      // It gives up once, not once for every remaining file.
      expect(proxy.connections, lessThan(8));
      expect(File(p.join(pc.path, 'big.bin')).existsSync(), isFalse);
      expect(pc.listSync(), hasLength(1));
      direct.close();
      client.close();
      await proxy.stop();
      return entry;
    }

    test('stops when the phone is gone and continues later', () async {
      final phone = await pair(server);
      final entry = await copyHalf(phone);
      final client = PcClient(phone);
      final result = await copier(client).copy([entry], pc.path);
      expect(result.failed, isEmpty);
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), big);
      expect(pc.listSync(), hasLength(1));
      client.close();
    });

    test('does not mix two versions of a file', () async {
      final phone = await pair(server);
      final entry = await copyHalf(phone);
      final changed = Uint8List.fromList(big.reversed.toList());
      await bigFile.writeAsBytes(changed);
      await bigFile.setLastModified(DateTime(2030));
      final client = PcClient(phone);
      await copier(client).copy([entry], pc.path);
      expect(await File(p.join(pc.path, 'big.bin')).readAsBytes(), changed);
      client.close();
    });

    test('follows the phone to a new address', () async {
      final phone = await pair(server);
      final dead = PcClient(phone.at('127.0.0.1', 1));
      final live = PcClient(phone);
      final entry = await bigEntry(live);
      var current = dead;
      final result = await Copier(
        phoneId: phone.fingerprint,
        client: () => current,
        reconnect: () async => current = live,
        onClash: (_) async => Clash.skip,
        retryDelay: Duration.zero,
      ).copy([entry], pc.path);
      expect(result.filesDone, 1);
      live.close();
      dead.close();
    });

    test('one bad folder does not stop the others', () async {
      await Directory(p.join(shared.path, 'Music')).create();
      await File(p.join(shared.path, 'Music', 'song')).writeAsString('la');
      await File(p.join(pc.path, 'DCIM')).writeAsString('a file in the way');
      final client = PcClient(await pair(server));
      final folders = (await client.list('Internal storage'))
          .where((e) => e.isFolder)
          .toList();
      final result = await copier(client).copy(folders, pc.path);
      expect(result.failed, hasLength(1));
      expect(File(p.join(pc.path, 'Music', 'song')).existsSync(), isTrue);
      client.close();
    });

    test('two folders with one name are not merged', () async {
      for (final from in ['one', 'two']) {
        final file = File(p.join(shared.path, from, 'Bali', 'a.txt'));
        await file.parent.create(recursive: true);
        await file.writeAsString(from);
      }
      final items = [
        for (final from in ['one', 'two'])
          RemoteEntry(path: 'Internal storage/$from/Bali', isFolder: true),
      ];
      final client = PcClient(await pair(server));
      await copier(client).copy(items, pc.path);
      client.close();
      expect(
        await File(p.join(pc.path, 'Bali', 'a.txt')).readAsString(),
        'one',
      );
      expect(
        await File(p.join(pc.path, 'Bali (1)', 'a.txt')).readAsString(),
        'two',
      );
      expect(pc.listSync(), hasLength(2));
    });

    test('many files with one name all arrive, across drops', () async {
      for (var i = 0; i < 12; i++) {
        final file = File(p.join(shared.path, 'many', '$i', 'x.bin'));
        await file.parent.create(recursive: true);
        await file.writeAsBytes(Uint8List(200000 + i)..[0] = i);
      }
      final phone = await pair(server);
      final proxy = await FlakyProxy.start(server.port, 8, 300000);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      final items = [
        for (var i = 0; i < 12; i++)
          RemoteEntry(
            path: 'Internal storage/many/$i/x.bin',
            isFolder: false,
            size: 200000 + i,
          ),
      ];
      final copying = copier(client);
      final result = await copying.copy(items, pc.path);
      expect((result.filesDone, result.failed.length), (12, 0));
      expect(result.bytesDone, result.bytesTotal);
      final arrived = <int>{};
      for (final file in pc.listSync().cast<File>()) {
        final bytes = await file.readAsBytes();
        expect(bytes, hasLength(200000 + bytes[0]));
        arrived.add(bytes[0]);
      }
      expect(arrived, hasLength(12));
      expect(pc.listSync(), hasLength(12));
      client.close();
      await proxy.stop();
    });

    test('asks one question at a time', () async {
      for (final name in ['1.txt', '2.txt', '3.txt', '4.txt']) {
        await File(p.join(shared.path, 'DCIM', name)).writeAsString('new');
        await File(p.join(pc.path, name)).writeAsString('old');
      }
      final client = PcClient(await pair(server));
      final items = (await client.list('Internal storage/DCIM'))
          .where((entry) => !entry.isFolder)
          .toList();
      var open = 0;
      final asked = <String>[];
      final result = await Copier(
        phoneId: client.phone.fingerprint,
        client: () => client,
        onClash: (path) async {
          expect(++open, 1);
          asked.add(p.basename(path));
          await Future<void>.delayed(const Duration(milliseconds: 30));
          open--;
          return path.endsWith('1.txt') ? Clash.replace : Clash.skip;
        },
      ).copy(items, pc.path);
      expect(asked, [for (final item in items) item.name]);
      expect(result.skipped, 3);
      expect(await File(p.join(pc.path, '1.txt')).readAsString(), 'new');
      expect(await File(p.join(pc.path, '2.txt')).readAsString(), 'old');
      client.close();
    });

    test('cancelling stops in the middle and leaves nothing', () async {
      final client = PcClient(await pair(server));
      await bigFile.writeAsBytes(Uint8List(60000000));
      final entry = await bigEntry(client);
      late Copier running;
      running = Copier(
        phoneId: client.phone.fingerprint,
        client: () => client,
        onClash: (_) async => Clash.skip,
        onProgress: (progress) {
          if (progress.bytesDone > 0) running.cancel();
        },
      );
      await expectLater(
        running.copy([entry], pc.path),
        throwsA(isA<CopyCancelled>()),
      );
      expect(running.progress.bytesDone, lessThan(entry.size));
      expect(pc.listSync(), isEmpty);
      client.close();
    });

    test('cancelling as the last piece arrives is still a cancel', () async {
      final client = PcClient(await pair(server));
      final files = await client.list('Internal storage/DCIM/Camera');
      late Copier running;
      running = Copier(
        phoneId: client.phone.fingerprint,
        client: () => client,
        onClash: (_) async => Clash.skip,
        onProgress: (progress) {
          if (progress.bytesDone == files.single.size) running.cancel();
        },
      );
      await expectLater(
        running.copy(files, pc.path),
        throwsA(isA<CopyCancelled>()),
      );
      expect(running.progress.failed, isEmpty);
      expect(pc.listSync(), isEmpty);
      client.close();
    });

    test('a closed connection starts no isolate, and ends its own', () async {
      final phone = await pair(server);
      final unused = ClientIsolate(phone)..close();
      await expectLater(
        unused.run((client, _) => client.list('')),
        throwsA(isA<SocketException>()),
      );
      expect(unused.isRunning, isFalse);

      final used = ClientIsolate(phone);
      await used.run((client, _) => client.list(''));
      expect(used.isRunning, isTrue);
      used.close();
      while (used.isRunning) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    test('goes on with a new connection when the old one is closed', () async {
      final phone = await pair(server);
      await bigFile.writeAsBytes(Uint8List(60000000));
      final first = PcClient(phone);
      final second = PcClient(phone);
      final entry = await bigEntry(first);
      var current = first;
      final result = await Copier(
        phoneId: phone.fingerprint,
        client: () => current,
        onClash: (_) async => Clash.skip,
        onProgress: (progress) {
          if (progress.bytesDone == 0 || current == second) return;
          current = second;
          first.close();
        },
        retryDelay: Duration.zero,
      ).copy([entry], pc.path);
      expect(result.failed, isEmpty);
      expect(current, second);
      expect(await File(p.join(pc.path, 'big.bin')).length(), entry.size);
      expect(pc.listSync(), hasLength(1));
      second.close();
    });

    test('says when this computer cannot save the file', () async {
      final client = PcClient(await pair(server));
      final entry = await bigEntry(client);
      final gone = p.join(pc.path, 'gone');
      final result = await copier(client).copy([entry], gone);
      expect(result.failed, hasLength(1));
      expect(result.diskProblem?.osError, isNotNull);
      client.close();
    });

    test('two files with one name never replace each other', () async {
      await Directory(p.join(shared.path, 'Pictures')).create();
      await File(p.join(shared.path, 'Pictures', 'A.jpg')).writeAsString('two');
      await File(p.join(pc.path, 'a.jpg')).writeAsString('old');
      final client = PcClient(await pair(server));
      final items = [
        ...await client.list('Internal storage/DCIM/Camera'),
        ...await client.list('Internal storage/Pictures'),
      ];
      await copier(client, clash: Clash.replace).copy(items, pc.path);
      expect(await File(p.join(pc.path, 'a.jpg')).readAsString(), 'photo');
      expect(await File(p.join(pc.path, 'A (1).jpg')).readAsString(), 'two');
      client.close();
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

    test('files dragged out together get different names', () {
      expect(distinctNames(['a.jpg', 'A.jpg', 'a (1).jpg', 'a.jpg', 'b']), [
        'a.jpg', 'A (1).jpg', 'a (1) (1).jpg', 'a (2).jpg', 'b', //
      ]);
    });

    test('reads a file in order across drops, for drag and drop', () async {
      final phone = await pair(server);
      final direct = PcClient(phone);
      final entry = await bigEntry(direct);
      final proxy = await FlakyProxy.start(server.port, 4, 600000);
      final client = PcClient(phone.at('127.0.0.1', proxy.port));
      ConnectionRetry connection() => ConnectionRetry(
        client: () => client,
        delay: const Duration(milliseconds: 10),
      );
      final received = BytesBuilder();
      await readFile(entry, connection(), received.add);
      expect(received.takeBytes(), big);
      expect(proxy.connections, greaterThan(4));

      await bigFile.setLastModified(DateTime(2030));
      await expectLater(
        readFile(entry, connection(), received.add),
        throwsA(isA<FriendlyException>()),
      );
      expect(received.length, 0);

      // A receiver that fails ends it, with its own error.
      await expectLater(
        readFile(
          await bigEntry(direct),
          connection(),
          (_) => throw StateError('no room'),
        ),
        throwsStateError,
      );

      // More refusals than connections must not use them all up.
      for (var i = 0; i < 10; i++) {
        await expectLater(
          readFile(entry, ConnectionRetry(client: () => direct), received.add),
          throwsA(isA<FriendlyException>()),
        );
      }
      await direct.list('').timeout(const Duration(seconds: 10));
      direct.close();
      client.close();
      await proxy.stop();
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

  test('the photo grid can be filtered', () async {
    final client = PcClient(await pair(server));
    Future<List<String>> names(MediaKind kind) async => [
      for (final entry in await client.media(MediaFilter(kind: kind)))
        entry.name,
    ];
    expect(await names(MediaKind.all), ['p.jpg', 'v.mp4']);
    expect(await names(MediaKind.photos), ['p.jpg']);
    expect(await names(MediaKind.videos), ['v.mp4']);

    await client.media(
      MediaFilter(
        album: 'a & b',
        oldestFirst: true,
        from: DateTime(2024, 3, 5),
      ),
    );
    expect(filters.last.album, 'a & b');
    expect(filters.last.oldestFirst, isTrue);
    expect(filters.last.from, DateTime(2024, 3, 5));
    client.close();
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

  group('video relay', () {
    final header = [0, 0, 0, 8, ...'ftyp'.codeUnits];
    final content = Uint8List.fromList([
      ...header,
      for (var i = 8; i < 300000; i++) i % 251,
    ]);
    const path = 'Internal storage/clip.mp4';
    late PcClient client;
    late VideoRelay relay;
    late HttpClient player;

    Future<void> startRelay([PcClient? through]) async {
      relay = await VideoRelay.start(
        (offset, etag) =>
            (through ?? client).openFile(path, offset: offset, etag: etag),
      );
    }

    Future<(HttpClientResponse, List<int>)> ask({
      String? range,
      Uri? url,
    }) async {
      final request = await player.getUrl(url ?? relay.url);
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      final body = <int>[];
      await response.forEach(body.addAll);
      return (response, body);
    }

    setUp(() async {
      await File(p.join(shared.path, 'clip.mp4')).writeAsBytes(content);
      client = PcClient(await pair(server));
      player = HttpClient()..findProxy = ((_) => 'DIRECT');
      await startRelay();
    });

    tearDown(() async {
      player.close(force: true);
      await relay.close();
      client.close();
    });

    test('gives the whole file or just the part asked for', () async {
      var (response, body) = await ask();
      expect(response.statusCode, 200);
      expect(body, content);

      (response, body) = await ask(range: 'bytes=1000-1999');
      expect(response.statusCode, 206);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 1000-1999/300000',
      );
      expect(body, content.sublist(1000, 2000));

      (response, body) = await ask(range: 'bytes=250000-');
      expect(body, content.sublist(250000));
      (response, body) = await ask(range: 'bytes=-500');
      expect(body, content.sublist(299500));
      (response, body) = await ask(range: 'bytes=300000-');
      expect(response.statusCode, 416);
    });

    test('only answers on this computer, at the secret address', () async {
      expect(relay.url.host, '127.0.0.1');
      for (final wrong in ['/', '/guess', '${relay.url.path}x']) {
        final (response, body) = await ask(url: relay.url.replace(path: wrong));
        expect(response.statusCode, 404);
        expect(body, isEmpty);
      }
    });

    test('refuses a playlist that is named like a video', () async {
      for (final text in [
        '#EXTM3U\nhttp://example.com/a\n',
        '\ufeff#EXTM3U\nhttp://example.com/a\n',
        '[playlist]\nFile1=http://example.com/a\n',
        '# mpv EDL v0\nhttp://example.com/a\n',
        '',
      ]) {
        await File(p.join(shared.path, 'clip.mp4')).writeAsString(text);
        await expectLater(startRelay(), throwsA(isA<FriendlyException>()));
      }
    });

    test('stops when the phone removes the computer', () async {
      server.removePc(server.paired.single);
      await expectLater(ask(), throwsA(isA<HttpException>()));
      await expectLater(startRelay(), refusedWith(401));
    });

    test('does not mix two versions of a file', () async {
      await File(p.join(shared.path, 'clip.mp4')).writeAsString('new');
      await expectLater(
        ask(range: 'bytes=100-'),
        throwsA(isA<HttpException>()),
      );
    });

    test('continues after the connection to the phone drops', () async {
      final proxy = await FlakyProxy.start(server.port, 2, 100000);
      final flaky = PcClient(client.phone.at('127.0.0.1', proxy.port));
      await relay.close();
      await startRelay(flaky);
      final (_, body) = await ask();
      expect(body, content);
      expect(proxy.connections, greaterThan(2));
      flaky.close();
      await proxy.stop();
    });

    test('stops asking the phone when the player leaves', () async {
      final big = await File(p.join(shared.path, 'clip.mp4'))
          .open(mode: FileMode.write);
      await big.writeFrom(header);
      await big.truncate(200 << 20);
      await big.close();
      final proxy = await FlakyProxy.start(server.port, 0, 0);
      final counted = PcClient(client.phone.at('127.0.0.1', proxy.port));
      await relay.close();
      await startRelay(counted);

      final request = await player.getUrl(relay.url);
      final response = await request.close();
      await response.first;
      (await response.detachSocket()).destroy();
      await Future<void>.delayed(const Duration(seconds: 2));
      final read = proxy.fromTarget;
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(proxy.fromTarget, read);
      expect(read, lessThan(150 << 20));
      counted.close();
      await proxy.stop();
    });

    group('in the background', () {
      Future<BackgroundVideoRelay> startBackground(
        PairedPhone phone, {
        Future<PairedPhone?> Function()? relocate,
      }) => BackgroundVideoRelay.start(
        phone,
        path,
        relocate: relocate ?? () async => null,
      );

      test('gives the file, and nothing after it closed', () async {
        final background = await startBackground(client.phone);
        final (_, body) = await ask(url: background.url);
        expect(body, content);
        await background.close();
        await expectLater(
          ask(url: background.url),
          throwsA(isA<SocketException>()),
        );
      });

      test('says why it cannot start', () async {
        await expectLater(
          startBackground(client.phone.at('127.0.0.1', 1)),
          throwsA(isA<TimeoutException>()),
        );
        // An error in the code itself must not leave the viewer waiting.
        await expectLater(
          startBackground(client.phone.at('127.0.0.1', 70000)),
          throwsA(isA<FriendlyException>()),
        );
        server.removePc(server.paired.single);
        await expectLater(startBackground(client.phone), refusedWith(401));
      });

      test('follows the phone to a new address', () async {
        final proxy = await FlakyProxy.start(server.port, 0, 0);
        final background = await startBackground(
          client.phone.at('127.0.0.1', proxy.port),
          relocate: () async => client.phone,
        );
        await proxy.stop();
        final (_, body) = await ask(url: background.url);
        expect(body, content);
        await background.close();
      });
    });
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
