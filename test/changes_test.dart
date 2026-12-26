import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_changes.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/uploader.dart';
import 'package:path/path.dart' as p;

import 'support.dart';

/// File operations on the phone, always through a real connection.
void main() {
  late Directory temp;
  late Directory phone;
  late PhoneServer server;
  late PairedPhone paired;
  late PcClient client;
  late List<String> scanned;
  final identity = Identity.generate();

  File onPhone(String path) => File(p.join(phone.path, path));

  Future<void> put(String path, String text) async {
    await onPhone(path).parent.create(recursive: true);
    await onPhone(path).writeAsString(text);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    phone = await Directory(p.join(temp.path, 'phone')).create();
    scanned = [];
    server = PhoneServer(
      identity: identity,
      deviceName: 'Phone',
      tree: SharedTree({'S': phone.path}),
      media: (_, _, _) async => [],
      albums: (_) async => [],
      thumbnail: (_, _) async => null,
      onFilesChanged: scanned.addAll,
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    server.openPairing();
    final attempt = await PairingAttempt.start(
      host: '127.0.0.1',
      port: server.port,
      pcName: 'PC',
    );
    server.acceptPairing();
    paired = await attempt.accepted;
    client = PcClient(paired);
    await put('a/one.txt', 'one');
    await put('b/one.txt', 'other');
    await put('b/two.txt', 'two');
  });

  tearDown(() async {
    client.close();
    await server.stop();
    await temp.delete(recursive: true);
  });

  test('changes need a paired PC', () async {
    server.removePc(server.paired.single);
    final refused = throwsA(
      isA<FriendlyException>().having((e) => e.status, 'status', 401),
    );
    final target = UploadTarget(
      folder: 'S',
      name: 'x',
      size: 1,
      modified: DateTime(2020),
    );
    await expectLater(client.createFolder('S', 'x'), refused);
    await expectLater(client.rename('S/a/one.txt', 'x'), refused);
    await expectLater(client.move(['S/a/one.txt'], 'S'), refused);
    await expectLater(client.trash(['S/a/one.txt']), refused);
    await expectLater(client.listTrash(), refused);
    await expectLater(client.restore(['x']), refused);
    await expectLater(client.deleteForever(['x']), refused);
    await expectLater(client.uploadStatus(target), refused);
    await expectLater(client.discardUpload(target), refused);
    expect(onPhone('a/one.txt').existsSync(), isTrue);
  });

  test('creates a folder, but not over something', () async {
    expect(await client.createFolder('S', 'new'), 'S/new');
    expect(Directory(p.join(phone.path, 'new')).existsSync(), isTrue);
    await expectLater(
      client.createFolder('S', 'new'),
      throwsA(isA<FriendlyException>()),
    );
  });

  test('refuses bad names', () async {
    for (final name in [
      '', '.', '..', '../x', 'a/b', r'a\b', 'a:b', ' a', 'a\n', //
      '.localfiles-trash', 'x' * 300,
    ]) {
      await expectLater(
        client.createFolder('S', name),
        throwsA(isA<FriendlyException>()),
        reason: name,
      );
      final result = await client.rename('S/a/one.txt', name);
      expect(result.error, isNotNull, reason: name);
    }
    expect(onPhone('a/one.txt').existsSync(), isTrue);
  });

  test('renames, and asks before a name that is taken', () async {
    final result = await client.rename('S/b/one.txt', 'uno.txt');
    expect(result.newPath, 'S/b/uno.txt');
    expect(onPhone('b/uno.txt').readAsStringSync(), 'other');
    expect(scanned, hasLength(2));

    final clash = await client.rename('S/b/uno.txt', 'two.txt');
    expect(clash.clash, isTrue);
    expect(onPhone('b/two.txt').readAsStringSync(), 'two');
  });

  group('moving', () {
    test('moves many and reports each', () async {
      final results = await client.move([
        'S/a/one.txt',
        'S/b/two.txt',
        'S/b/missing',
      ], 'S/b');
      expect(results[0].clash, isTrue);
      expect(results[1].isDone, isTrue);
      expect(results[2].error, isNotNull);
      expect(onPhone('a/one.txt').readAsStringSync(), 'one');
      expect(onPhone('b/one.txt').readAsStringSync(), 'other');
    });

    test('keeps both when asked', () async {
      final result = await client.move(
        ['S/a/one.txt'],
        'S/b',
        clash: Clash.keepBoth,
      );
      expect(result.single.newPath, 'S/b/one (1).txt');
      expect(onPhone('b/one.txt').readAsStringSync(), 'other');
      expect(onPhone('b/one (1).txt').readAsStringSync(), 'one');
    });

    test('replacing sends the old file to the trash', () async {
      await client.move(['S/a/one.txt'], 'S/b', clash: Clash.replace);
      expect(onPhone('b/one.txt').readAsStringSync(), 'one');
      final trashed = (await client.listTrash()).single;
      expect(trashed.original, 'S/b/one.txt');
      await client.restore([trashed.id]);
      expect(onPhone('b/one (1).txt').readAsStringSync(), 'other');
    });

    test('never moves a folder into itself', () async {
      await put('a/in/x', 'x');
      for (final target in ['S/a', 'S/a/in']) {
        final result = await client.move(['S/a'], target);
        expect(result.single.error, contains('into itself'));
      }
      expect(onPhone('a/in/x').existsSync(), isTrue);
    });

    test('never replaces a folder with its own content', () async {
      await put('a/a/x', 'x');
      final result = await client.move(['S/a/a'], 'S', clash: Clash.replace);
      expect(result.single.error, isNotNull);
      expect(onPhone('a/a/x').existsSync(), isTrue);
      expect(onPhone('a/one.txt').existsSync(), isTrue);
    });
  });

  test('protects what must stay', () async {
    await put('Android/data/x', 'x');
    for (final path in [
      'S',
      'S/Android',
      'S/android',
      'S/Android/data',
      'S/a/..',
      'S/a/../b',
      'S/../secret',
      'Other/x',
    ]) {
      expect((await client.trash([path])).single.error, isNotNull);
      expect((await client.move([path], 'S/b')).single.error, isNotNull);
      expect((await client.rename(path, 'z')).error, isNotNull);
    }
    expect(onPhone('Android/data/x').existsSync(), isTrue);
    expect(onPhone('b/two.txt').existsSync(), isTrue);
  });

  group('the trash', () {
    test('holds a folder and puts it back', () async {
      await put('b/deep/three.txt', '333');
      expect((await client.trash(['S/b'])).single.isDone, isTrue);
      expect(Directory(p.join(phone.path, 'b')).existsSync(), isFalse);
      final names = (await client.list('S')).map((entry) => entry.name);
      expect(names, ['a']);

      final item = (await client.listTrash()).single;
      expect(item.original, 'S/b');
      expect(item.entry.isFolder, isTrue);
      expect(item.fileCount, 3);
      expect(item.entry.size, 11);

      final back = await client.restore([item.id]);
      expect(back.single.newPath, 'S/b');
      expect(onPhone('b/deep/three.txt').readAsStringSync(), '333');
      expect(await client.listTrash(), isEmpty);
    });

    test(
      'puts a file back when its folder is gone or its name taken',
      () async {
        await client.trash(['S/a/one.txt']);
        await Directory(p.join(phone.path, 'a')).delete();
        await client.restore([(await client.listTrash()).single.id]);
        expect(onPhone('a/one.txt').readAsStringSync(), 'one');

        await client.trash(['S/a/one.txt']);
        await put('a/one.txt', 'newer');
        await client.restore([(await client.listTrash()).single.id]);
        expect(onPhone('a/one.txt').readAsStringSync(), 'newer');
        expect(onPhone('a/one (1).txt').readAsStringSync(), 'one');
      },
    );

    test('keeps two files with the same path apart', () async {
      await client.trash(['S/a/one.txt']);
      await put('a/one.txt', 'second');
      await client.trash(['S/a/one.txt']);
      expect(await client.listTrash(), hasLength(2));
    });

    test('keeps a file that changed since it was listed', () async {
      final entry = (await client.list('S/a')).single;
      await put('a/one.txt', 'changed');
      final results = await client.trash(
        [entry.path],
        versions: {entry.path: entry.version},
      );
      expect(results.single.error, contains('changed'));
      expect(onPhone('a/one.txt').existsSync(), isTrue);

      final fresh = (await client.list('S/a')).single;
      final again = await client.trash(
        [fresh.path],
        versions: {fresh.path: fresh.version},
      );
      expect(again.single.isDone, isTrue);
    });

    test('deletes forever only what is in it', () async {
      for (final id in ['../a', 'S/a', '', '..', 'f' * 24]) {
        expect((await client.deleteForever([id])).single.error, isNotNull);
      }
      expect(onPhone('a/one.txt').existsSync(), isTrue);
      await client.trash(['S/a/one.txt']);
      final id = (await client.listTrash()).single.id;
      expect((await client.deleteForever([id])).single.isDone, isTrue);
      expect(await client.listTrash(), isEmpty);
      expect(onPhone('b/two.txt').existsSync(), isTrue);
    });

    test('cannot itself be changed as a normal folder', () async {
      await client.trash(['S/a/one.txt']);
      final item = (await client.listTrash()).single;
      for (final path in [
        item.entry.path,
        'S/$trashFolder',
        'S/${trashFolder.toUpperCase()}',
      ]) {
        expect((await client.trash([path])).single.error, isNotNull);
        expect((await client.rename(path, 'z')).error, isNotNull);
      }
      final into = await client.move(['S/b/two.txt'], 'S/$trashFolder');
      expect(into.single.error, isNotNull);
    });

    test('takes hundreds of files at once', () async {
      for (var i = 0; i < 120; i++) {
        await put('many/file $i', '$i');
      }
      final entries = await client.list('S/many');
      final results = await client.trash([for (final e in entries) e.path]);
      expect(results.where((r) => r.isDone), hasLength(120));
      expect(await client.listTrash(), hasLength(120));
    });
  });

  group('copying to the phone', () {
    late Directory pc;
    late Uint8List big;

    setUp(() async {
      pc = await Directory(p.join(temp.path, 'pc')).create();
      big = Uint8List.fromList(List.generate(3000000, (i) => i * 7 % 251));
      await File(p.join(pc.path, 'big.bin')).writeAsBytes(big);
      await File(p.join(pc.path, 'big.bin')).setLastModified(DateTime(2020));
    });

    Uploader uploader(
      PcClient client, {
      Clash clash = Clash.skip,
      void Function()? onProgress,
    }) => Uploader(
      client: () => client,
      onClash: (_) async => clash,
      onProgress: (_) => onProgress?.call(),
      retryDelay: const Duration(milliseconds: 10),
    );

    List<String> hidden() => [
      for (final item in Directory(phone.path).listSync(recursive: true))
        if (item.path.endsWith('.part')) item.path,
    ];

    test('copies a folder with contents and dates', () async {
      await Directory(p.join(pc.path, 'b', 'sub')).create(recursive: true);
      await File(p.join(pc.path, 'b', 'sub', 'empty')).create();
      final result = await uploader(client)
          .copy([p.join(pc.path, 'b'), p.join(pc.path, 'big.bin')], 'S');
      expect(result.failed, isEmpty);
      expect(result.filesDone, 2);
      expect(onPhone('b/sub/empty').existsSync(), isTrue);
      expect(onPhone('b/two.txt').existsSync(), isTrue);
      expect(onPhone('big.bin').readAsBytesSync(), big);
      expect(onPhone('big.bin').lastModifiedSync(), DateTime(2020));
      expect(hidden(), isEmpty);
    });

    test('continues after drops', () async {
      final proxy = await FlakyProxy.start(server.port, 8, 900000);
      final flaky = PcClient(paired.at('127.0.0.1', proxy.port));
      final result = await uploader(flaky)
          .copy([p.join(pc.path, 'big.bin')], 'S');
      expect(result.failed, isEmpty);
      expect(onPhone('big.bin').readAsBytesSync(), big);
      expect(hidden(), isEmpty);
      flaky.close();
      await proxy.stop();
    });

    test('gives up when nothing arrives, without a half file', () async {
      final proxy = await FlakyProxy.start(server.port, 1, 1500000)
        ..deadAfter = 1;
      final flaky = PcClient(paired.at('127.0.0.1', proxy.port));
      await expectLater(
        uploader(flaky).copy([p.join(pc.path, 'big.bin')], 'S'),
        throwsA(isA<ConnectionLostException>()),
      );
      expect(onPhone('big.bin').existsSync(), isFalse);
      flaky.close();
      await proxy.stop();
    });

    test('asks before a name that is taken', () async {
      await put('big.bin', 'mine');
      final source = [p.join(pc.path, 'big.bin')];
      final skipped = await uploader(client).copy(source, 'S');
      expect(skipped.skipped, 1);
      expect(onPhone('big.bin').readAsStringSync(), 'mine');

      await uploader(client, clash: Clash.keepBoth).copy(source, 'S');
      expect(onPhone('big.bin').readAsStringSync(), 'mine');
      expect(onPhone('big (1).bin').readAsBytesSync(), big);

      await uploader(client, clash: Clash.replace).copy(source, 'S');
      expect(onPhone('big.bin').readAsBytesSync(), big);
      expect((await client.listTrash()).single.original, 'S/big.bin');
      expect(hidden(), isEmpty);
    });

    test('cancelling leaves nothing behind', () async {
      late Uploader running;
      running = uploader(
        client,
        onProgress: () {
          if (running.progress.bytesDone > 500000) running.cancel();
        },
      );
      await expectLater(
        running.copy([p.join(pc.path, 'big.bin')], 'S'),
        throwsA(isA<CopyCancelled>()),
      );
      expect(onPhone('big.bin').existsSync(), isFalse);
      expect(hidden(), isEmpty);
    });

    test('one bad name does not stop the others', () async {
      await File(p.join(pc.path, 'bad:name')).writeAsString('x');
      final result = await uploader(client)
          .copy([p.join(pc.path, 'bad:name'), p.join(pc.path, 'big.bin')], 'S');
      expect(result.failed, hasLength(1));
      expect(onPhone('big.bin').existsSync(), isTrue);
    }, skip: Platform.isWindows ? 'Windows has no such names' : false);
  });
}
