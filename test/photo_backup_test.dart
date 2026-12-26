import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/photo_backup.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/backup_state.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:path/path.dart' as p;

import '../tool/fake_phone.dart' show scan;
import 'support.dart';

void main() {
  late Directory temp;
  late Directory shared;
  late Directory pc;
  late PhoneServer server;
  late PairedPhone phone;
  late PcClient client;
  late BackupHistory history;
  var listed = 0;

  Future<File> photo(String path, String content, [DateTime? date]) async {
    final file = File(p.join(shared.path, path));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    await file.setLastModified(date ?? DateTime(2026, 1, 1, 12));
    return file;
  }

  /// Everything in the backup folder, by path.
  Future<Map<String, String>> copies() async => {
    await for (final item in pc.list(recursive: true))
      if (item is File)
        p.posix.joinAll(p.split(p.relative(item.path, from: pc.path))):
            await item.readAsString(),
  };

  Future<Map<String, String>> onPhone() async => {
    await for (final item in shared.list(recursive: true))
      if (item is File)
        item.path:
            '${await item.lastModified()} ${(await item.readAsBytes()).length}',
  };

  PhotoBackup backup({
    PcClient? using,
    DateTime? since,
    int pageSize = 200,
    bool Function()? isPaused,
    void Function()? onProgress,
  }) => PhotoBackup(
    phoneId: phone.fingerprint,
    client: () => using ?? client,
    folder: pc.path,
    history: history,
    since: since,
    pageSize: pageSize,
    isPaused: isPaused,
    onProgress: onProgress,
    retryDelay: const Duration(milliseconds: 5),
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    shared = await Directory(p.join(temp.path, 'phone')).create();
    pc = await Directory(p.join(temp.path, 'pc')).create();
    history = BackupHistory();
    listed = 0;
    final tree = SharedTree({'S': shared.path});
    server = PhoneServer(
      identity: Identity.generate(),
      deviceName: 'Phone',
      tree: tree,
      albums: (_) async => [],
      media: (_, offset, limit) async {
        listed++;
        final all = await scan(tree, shared.path);
        return all.skip(offset).take(limit).toList();
      },
      thumbnail: (_, _) async => Uint8List(0),
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    server.openPairing();
    final attempt = await PairingAttempt.start(
      host: '127.0.0.1',
      port: server.port,
      pcName: 'PC',
    );
    server.acceptPairing();
    phone = await attempt.accepted;
    client = PcClient(phone);
  });

  tearDown(() async {
    client.close();
    await server.stop();
    await temp.delete(recursive: true);
  });

  test('copies photos by album and leaves the phone as it was', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    await photo('Pictures/Screenshots/a.jpg', 'two');
    await photo('Download/notes.txt', 'not a photo');
    final before = await onPhone();
    final round = backup();
    await round.run(full: true);
    expect(round.filesDone, 2);
    expect(await copies(), {'Camera/a.jpg': 'one', 'Screenshots/a.jpg': 'two'});
    expect(
      await File(p.join(pc.path, 'Camera', 'a.jpg')).lastModified(),
      DateTime(2026, 1, 1, 12),
    );
    expect(await onPhone(), before);
  });

  test('copies nothing twice, also when a copy here was removed', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    await photo('DCIM/Camera/b.jpg', 'two');
    await backup().run(full: true);
    await File(p.join(pc.path, 'Camera', 'a.jpg')).delete();
    final again = backup();
    await again.run(full: true);
    expect(again.filesTotal, 0);
    expect(await copies(), {'Camera/b.jpg': 'two'});
  });

  test('recognizes its files after the history was lost', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    // Same album name and file name, but another photo.
    await photo('Backup/Camera/a.jpg', 'other', DateTime(2025));
    await backup().run(full: true);
    final before = await copies();
    expect(before.values, unorderedEquals(['one', 'other']));
    history = BackupHistory();
    await backup().run(full: true);
    expect(await copies(), before);
    expect(history.versions, hasLength(2));
  });

  test('never replaces a file that is already on the PC', () async {
    await photo('DCIM/Camera/a.jpg', 'phone');
    await Directory(p.join(pc.path, 'Camera')).create();
    await File(p.join(pc.path, 'Camera', 'a.jpg')).writeAsString('mine!');
    await backup().run(full: true);
    expect(await copies(), {
      'Camera/a.jpg': 'mine!',
      'Camera/a (1).jpg': 'phone',
    });
  });

  test('an edited photo is added beside the first version', () async {
    await photo('DCIM/Camera/a.jpg', 'first');
    await backup().run(full: true);
    await photo('DCIM/Camera/a.jpg', 'edited', DateTime(2026, 2));
    await backup().run(full: true);
    expect(await copies(), {
      'Camera/a.jpg': 'first',
      'Camera/a (1).jpg': 'edited',
    });
  });

  test('a photo that was moved on the phone is not copied again', () async {
    final file = await photo('DCIM/Camera/a.jpg', 'one');
    await backup().run(full: true);
    await Directory(p.join(shared.path, 'Trip')).create();
    await file.rename(p.join(shared.path, 'Trip', 'beach.jpg'));
    final again = backup();
    await again.run(full: true);
    expect(again.filesTotal, 0);
    expect(history.versions.keys, ['S/Trip/beach.jpg']);
  });

  test('photos with the same size and date are all copied', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    await backup().run(full: true);
    await photo('DCIM/Camera/b.jpg', 'two');
    await backup().run(full: true);
    expect(await copies(), {'Camera/a.jpg': 'one', 'Camera/b.jpg': 'two'});
  });

  test('can leave out what was there before', () async {
    await photo('DCIM/Camera/old.jpg', 'old', DateTime(2025));
    await photo('DCIM/Camera/new.jpg', 'new', DateTime(2027));
    await backup(since: DateTime(2026)).run(full: true);
    expect(await copies(), {'Camera/new.jpg': 'new'});
  });

  test('a quick look stops at a page without anything new', () async {
    for (var day = 1; day <= 6; day++) {
      await photo('DCIM/Camera/$day.jpg', '$day', DateTime(2026, 1, day));
    }
    await backup(pageSize: 2).run(full: true);
    expect(await copies(), hasLength(6));
    await photo('DCIM/Camera/7.jpg', '7', DateTime(2026, 1, 7));
    await photo('DCIM/Camera/0.jpg', '0', DateTime(2025));
    listed = 0;
    await backup(pageSize: 2).run(full: false);
    expect(listed, 2);
    expect((await copies()).keys, contains('Camera/7.jpg'));
    expect((await copies()).keys, isNot(contains('Camera/0.jpg')));
    await backup(pageSize: 2).run(full: true);
    expect(await copies(), hasLength(8));
  });

  test('a later round continues a file where the connection broke', () async {
    final big = 'x' * 3000000;
    await photo('DCIM/Camera/a.mp4', big);
    final proxy = await FlakyProxy.start(server.port, 1, 1500000);
    proxy.deadAfter = 1;
    final flaky = PcClient(phone.at('127.0.0.1', proxy.port));
    await expectLater(
      backup(using: flaky).run(full: true),
      throwsA(isA<ConnectionLostException>()),
    );
    expect(history.versions, isEmpty);
    // The unfinished file does not look finished.
    expect((await copies()).keys.single, endsWith('.part'));

    proxy.deadAfter = 1 << 30;
    final before = proxy.fromTarget;
    await backup(using: flaky).run(full: true);
    expect(proxy.fromTarget - before, lessThan(big.length));
    expect(await copies(), {'Camera/a.mp4': big});
    flaky.close();
    await proxy.stop();
  });

  test('one bad file does not stop the others', () async {
    await photo('DCIM/Camera/a.jpg', 'one', DateTime(2026, 1, 2));
    await photo('DCIM/Camera/b.jpg', 'two');
    var isDeleted = false;
    final round = backup(
      onProgress: () {
        if (isDeleted) return;
        isDeleted = true;
        // Listed by now, but gone before it is copied.
        File(p.join(shared.path, 'DCIM', 'Camera', 'a.jpg')).deleteSync();
      },
    );
    await round.run(full: true);
    expect(round.failed.single, startsWith('a.jpg: '));
    expect(await copies(), {'Camera/b.jpg': 'two'});
  });

  test('stops when the folder is gone, and does not create it', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    await pc.delete();
    await expectLater(backup().run(full: true), throwsA(isA<BackupBlocked>()));
    expect(await pc.exists(), isFalse);
    expect(history.versions, isEmpty);
    await pc.create();
  });

  test('waits while the person copies, and can be cancelled', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    final round = backup(isPaused: () => true);
    final done = expectLater(
      round.run(full: true),
      throwsA(isA<CopyCancelled>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(round.filesTotal, 1);
    expect(await copies(), isEmpty);
    round.cancel();
    await done;
  });

  group('settings', () {
    late PcState state;

    Future<void> settled() async {
      while (state.backup.lastFinished == null ||
          state.backup.running != null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    setUp(() => state = PcState(JsonStore(temp.path, 'pc.json')));
    tearDown(() async {
      state.backup.dispose();
      state.client?.close();
    });

    test('is off at first, and keeps its choices after a restart', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(phone);
      await state.load();
      expect(state.backup.status, BackupStatus.off);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      expect(state.backup.status, BackupStatus.upToDate);
      expect(await copies(), {'Camera/a.jpg': 'one'});
      state.backup.dispose();
      state.client?.close();

      await photo('DCIM/Camera/b.jpg', 'two');
      state = PcState(JsonStore(temp.path, 'pc.json'));
      await state.load();
      expect(state.backup.folder, pc.path);
      while (state.backup.count < 2 || state.backup.running != null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await copies(), {'Camera/a.jpg': 'one', 'Camera/b.jpg': 'two'});
    });

    test('does nothing once turned off', () async {
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      await state.backup.turnOff();
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.backup.runNow();
      expect(await copies(), isEmpty);
      expect(state.backup.status, BackupStatus.off);
    });

    test('waits for a yes when another phone is paired', () async {
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(
        PairedPhone(
          fingerprint: 'other',
          name: 'Other',
          token: phone.token,
          host: phone.host,
          port: phone.port,
        ),
      );
      expect(state.backup.status, BackupStatus.otherPhone);
      await state.backup.runNow();
      expect(await copies(), isEmpty);
      await state.usePhone(phone);
      await state.backup.turnOn();
      await settled();
      expect(await copies(), {'Camera/a.jpg': 'one'});
    });

    test('says when the folder is gone, and goes on when it is back', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(phone);
      await pc.delete();
      await state.backup.setUp(pc.path, onlyNew: false);
      while (state.backup.problem == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(state.backup.status, BackupStatus.blocked);
      expect(state.backup.problem, contains('cannot be found'));
      await pc.create();
      await state.backup.runNow();
      expect(state.backup.status, BackupStatus.upToDate);
      expect(await copies(), {'Camera/a.jpg': 'one'});
    });
  });
}
