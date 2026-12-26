import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/media_row.dart';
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

  test(
    'a lagging photo index shows no deleted files and keeps pages',
    () async {
      // Stands in for Android's index, which still lists what has moved.
      final tree = SharedTree({'S': phone.path});
      final index = ['a/one.txt', 'b/one.txt', 'b/two.txt'];
      Future<List<RemoteEntry>> page(int offset) => Future.wait([
        for (final path in index.skip(offset).take(2))
          indexedEntry(
            tree,
            onPhone(path).path,
            taken: DateTime(2026),
            isVideo: false,
          ),
      ]);

      await client.trash(['S/a/one.txt']);
      expect((await page(0)).map((e) => e.path), ['', 'S/b/one.txt']);
      expect((await page(2)).map((e) => e.path), ['S/b/two.txt']);
    },
  );

  test('photos are listed once the index has followed a change', () async {
    final indexed = Completer<void>();
    final slow = PhoneServer(
      identity: identity,
      deviceName: 'Phone',
      tree: SharedTree({'S': phone.path}),
      media: (_, _, _) async => [],
      albums: (_) async => [],
      thumbnail: (_, _) async => null,
      paired: server.paired,
      onFilesChanged: (_) => indexed.future,
    );
    await slow.start(port: 0, address: InternetAddress.loopbackIPv4);
    final other = PcClient(paired.at('127.0.0.1', slow.port));
    addTearDown(() async {
      other.close();
      await slow.stop();
    });

    var answered = false;
    await other.trash(['S/a/one.txt']);
    final photos = other.media(MediaFilter()).then((_) => answered = true);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(answered, isFalse);
    indexed.complete();
    await photos;
    expect(answered, isTrue);
  });

  test('changes need a paired PC', () async {
    server.removePc(server.paired.single);
    final refused = throwsA(
      isA<FriendlyException>().having((e) => e.status, 'status', 401),
    );
    final target = UploadTarget(
      id: 'x',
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

    test('a failed replace keeps the old file in place', () async {
      // Another storage, where Android cannot simply move a file to.
      final card = await Directory('/dev/shm').createTemp('localfiles');
      final file = File(p.join(card.path, 'one.txt'));
      await file.writeAsString('on the card');
      final changes = PhoneChanges(
        SharedTree({'S': phone.path, 'Card': card.path}),
      );
      final results = await changes.move(
        ['S/a/one.txt'],
        'Card',
        Clash.replace,
      );
      expect(results.single.error, contains('memory card'));
      expect(await file.readAsString(), 'on the card');
      expect(onPhone('a/one.txt').existsSync(), isTrue);
      expect(await changes.listTrash(), isEmpty);
      await card.delete(recursive: true);
    }, skip: Directory('/dev/shm').existsSync() ? false : 'Needs two disks');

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

    test('takes a listed folder with its version', () async {
      final entry = (await client.list('S')).first;
      final results = await client.trash(
        [entry.path],
        versions: {entry.path: entry.version},
      );
      expect(results.single.isDone, isTrue);
    });

    test('still finds an item whose note is lost', () async {
      await client.trash(['S/a/one.txt', 'S/b/two.txt']);
      for (final item in await client.listTrash()) {
        final slot = p.join(phone.path, trashFolder, item.id);
        await File(p.join(slot, 'info.json')).delete();
      }
      final items = await client.listTrash();
      expect(items, hasLength(2));
      expect(items.first.fileCount, 1);
      await client.deleteForever([items.first.id]);
      final back = await client.restore([items.last.id]);
      expect(back.single.newPath, startsWith('S/Restored from trash/'));
      expect(await client.listTrash(), isEmpty);
    });

    test('stops a long change when the PC is removed', () async {
      for (var i = 0; i < 20; i++) {
        await put('many/$i', '$i');
      }
      var asked = 0;
      final results = await server.changes.trash([
        for (var i = 0; i < 20; i++) 'S/many/$i',
      ], isAllowed: () => ++asked <= 5);
      expect(results.where((r) => r.isDone), hasLength(5));
      expect(onPhone('many/5').existsSync(), isTrue);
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

    test('learns that a file is complete when the answer got lost', () async {
      final target = UploadTarget(
        id: 'copy 1',
        folder: 'S',
        name: 'x',
        size: 1,
        modified: DateTime(2020),
      );
      Stream<List<int>> body() => Stream.value([65]);
      await client.upload(target, 0, Clash.keepBoth, body());
      final status = await client.uploadStatus(target);
      expect(status.finishedPath, 'S/x');

      final again = UploadTarget(
        id: 'copy 2',
        folder: 'S',
        name: 'x',
        size: 1,
        modified: DateTime(2020),
      );
      expect((await client.uploadStatus(again)).finishedPath, isNull);
      expect((await client.uploadStatus(again)).isTaken, isTrue);
    });

    test('refuses a file that changes while it is copied', () async {
      final file = File(p.join(pc.path, 'big.bin'));
      // Large enough that it is still on its way when the first news arrives.
      const size = 30000000;
      await file.writeAsBytes(Uint8List(size));
      var changed = false;
      final result = await uploader(
        client,
        onProgress: () {
          if (changed) return;
          changed = true;
          file.writeAsBytesSync([1, 2, 3], mode: FileMode.append);
        },
      ).copy([file.path], 'S');
      // The change comes before the file's turn, so the whole new file arrives.
      expect(result.failed, isEmpty);
      expect(onPhone('big.bin').lengthSync(), size + 3);

      await onPhone('big.bin').delete();
      changed = false;
      late Uploader running;
      running = uploader(
        client,
        onProgress: () {
          if (changed || running.progress.bytesDone == 0) return;
          changed = true;
          file.writeAsBytesSync([4], mode: FileMode.append);
        },
      );
      final second = await running.copy([file.path], 'S');
      expect(second.failed.single, contains('changed'));
      expect(onPhone('big.bin').existsSync(), isFalse);
      expect(hidden(), isEmpty);
    });

    test('says why the file stopped, not that the connection did', () async {
      final target = UploadTarget(
        id: 'stops',
        folder: 'S',
        name: 'stops.bin',
        size: 10,
        modified: DateTime(2020),
      );
      for (final sent in [0, 5]) {
        Stream<List<int>> content() async* {
          if (sent > 0) yield List.filled(sent, 1);
          throw const FriendlyException('It changed.');
        }

        await expectLater(
          client.upload(target, 0, Clash.ask, content()),
          throwsA(isA<FriendlyException>()),
        );
        await client.discardUpload(target);
      }
    });

    test('says that links are not copied', () async {
      await Link(p.join(pc.path, 'link')).create(pc.path);
      final result = await uploader(client)
          .copy([p.join(pc.path, 'link'), p.join(pc.path, 'gone')], 'S');
      expect(result.failed, hasLength(2));
    });

    test('cancelling leaves nothing behind', () async {
      await File(p.join(pc.path, 'big.bin')).writeAsBytes(Uint8List(30000000));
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
