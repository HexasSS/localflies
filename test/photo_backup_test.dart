import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/copier.dart';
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

  /// Deleted on the phone, but still in its photo index.
  final gone = <String>{};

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
    Set<String>? albums,
    BackupHistory? ignored,
    Map<String, BackupFailure> earlierFailures = const {},
    int pageSize = 200,
    bool Function()? isPaused,
    void Function()? onProgress,
  }) => PhotoBackup(
    phoneId: phone.fingerprint,
    client: () => using ?? client,
    folder: pc.path,
    history: history,
    albums: albums,
    ignored: ignored,
    earlierFailures: earlierFailures,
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
    gone.clear();
    final tree = SharedTree({'S': shared.path});
    server = PhoneServer(
      identity: Identity.generate(),
      deviceName: 'Phone',
      tree: tree,
      albums: (_) async {
        final albums = <String, List<RemoteEntry>>{};
        for (final entry in await scan(tree, shared.path)) {
          (albums[p.posix.dirname(entry.path)] ??= []).add(entry);
        }
        return [
          for (final MapEntry(key: path, value: files) in albums.entries)
            Album(
              id: path,
              name: p.posix.basename(path),
              count: files.length,
              cover: gone.contains(files.first.path)
                  ? const RemoteEntry(path: '', isFolder: false)
                  : files.first,
            ),
        ];
      },
      media: (filter, offset, limit) async {
        listed++;
        final all = (await scan(tree, shared.path)).where(
          (entry) =>
              filter.album == null ||
              p.posix.dirname(entry.path) == filter.album,
        );
        return [
          for (final entry in all.skip(offset).take(limit))
            gone.contains(entry.path)
                ? const RemoteEntry(path: '', isFolder: false)
                : entry,
        ];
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
    final old = await photo('DCIM/Camera/old.jpg', 'old');
    final ignored = await photosOnPhone(
      (offset, limit) =>
          client.media(const MediaFilter(), offset: offset, limit: limit),
    );
    // Older than the rest, but it arrived later.
    await photo('DCIM/Camera/new.jpg', 'new', DateTime(2020));
    // Moving an old photo does not make it new.
    await old.rename(p.join(shared.path, 'DCIM', 'moved.jpg'));
    await backup(ignored: ignored).run(full: true);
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

  test('takes only the chosen folders, not ones with the same name', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    await photo('Old/Camera/b.jpg', 'two');
    await photo('DCIM/Camera/Trip/c.jpg', 'three');
    await backup(albums: {'S/DCIM/Camera'}).run(full: true);
    expect(await copies(), {'Camera/a.jpg': 'one'});
    // Choosing more later adds what is missing, and nothing twice.
    final more = backup(albums: {'S/DCIM/Camera', 'S/Old/Camera'});
    await more.run(full: true);
    expect(more.filesDone, 1);
    expect(await copies(), {'Camera/a.jpg': 'one', 'Camera/b.jpg': 'two'});
  });

  test('new photos elsewhere do not hide one in a chosen folder', () async {
    await photo('DCIM/Camera/old.jpg', 'old', DateTime(2026, 1, 1));
    const albums = {'S/DCIM/Camera'};
    await backup(albums: albums, pageSize: 2).run(full: true);
    await photo('DCIM/Camera/new.jpg', 'new', DateTime(2026, 1, 2));
    for (var day = 3; day <= 8; day++) {
      await photo('WhatsApp/$day.jpg', '$day', DateTime(2026, 1, day));
    }
    await backup(albums: albums, pageSize: 2).run(full: false);
    expect((await copies()).keys, {'Camera/old.jpg', 'Camera/new.jpg'});
  });

  test('a later round continues a file where the connection broke', () async {
    final big = 'x' * 3000000;
    await photo('DCIM/Camera/a.mp4', big);
    // One connection lists the photos, the second one copies them.
    final proxy = await FlakyProxy.start(server.port, 2, 1500000);
    proxy.deadAfter = 2;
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
    expect(round.failed.keys.single, 'S/DCIM/Camera/a.jpg');
    expect(round.failed.values.single.message, startsWith('a.jpg: '));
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

  test('cancelling just before a file starts leaves it out', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    late final PhotoBackup round;
    round = backup(
      onProgress: () {
        // Set right before the file is looked at.
        if (round.current == 'a.jpg') round.cancel();
      },
    );
    await expectLater(round.run(full: true), throwsA(isA<CopyCancelled>()));
    expect(await copies(), isEmpty);
  });

  test('tries failed files again only when it should', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    final version = '3-${DateTime(2026, 1, 1, 12).millisecondsSinceEpoch}';
    Future<int?> tried(bool full, {bool isTooLarge = false}) async {
      history = BackupHistory();
      final round = backup(
        earlierFailures: {
          'S/DCIM/Camera/a.jpg': BackupFailure(
            version,
            'No.',
            isTooLarge: isTooLarge,
          ),
        },
      );
      await round.run(full: full);
      expect(round.failed, hasLength(1 - round.filesTotal!));
      return round.filesTotal;
    }

    expect(await tried(false), 0);
    expect(await tried(true, isTooLarge: true), 0);
    expect(await tried(true), 1);
  });

  test('removes only its own unfinished files', () async {
    await photo('DCIM/Camera/a.jpg', 'one');
    final album = await Directory(p.join(pc.path, 'Camera')).create();
    final own = File(p.join(album.path, '.localfiles-backup-0123.part'));
    final other = File(p.join(album.path, '.localfiles-0123.part'));
    await own.writeAsString('x');
    await other.writeAsString('x');
    await backup().run(full: true);
    expect(await own.exists(), isFalse);
    expect(await other.exists(), isTrue);
  });

  group('settings', () {
    late PcState state;

    Future<void> settled() async {
      while (state.backup.lastFinished == null ||
          state.backup.running != null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      // Waits for a round that is still saving.
      await state.backup.look();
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
      await state.backup.look();
      expect(await copies(), {'Camera/a.jpg': 'one', 'Camera/b.jpg': 'two'});
    });

    test('a file is only called safe while its copy is there', () async {
      final a = await photo('DCIM/Camera/a.jpg', 'one');
      await photo('DCIM/Camera/b.jpg', 'two');
      await photo('Download/c.jpg', 'three');
      await state.usePhone(phone);
      Future<Set<String>> safe() async => state.backup.findCopies([
        ...await client.list('S/DCIM/Camera'),
        ...await client.list('S/Download'),
      ]);
      expect(await safe(), isEmpty);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      const all = {
        'S/DCIM/Camera/a.jpg',
        'S/DCIM/Camera/b.jpg',
        'S/Download/c.jpg',
      };
      expect(await safe(), all);

      // The history still has the copy that is removed here.
      final copy = File(p.join(pc.path, 'Camera', 'b.jpg'));
      await copy.delete();
      expect(state.backup.count, 3);
      expect(await safe(), all.difference({'S/DCIM/Camera/b.jpg'}));

      // One that was cut short is no copy either.
      await copy.writeAsString('tw');
      await copy.setLastModified(DateTime(2026, 1, 1, 12));
      expect(await safe(), all.difference({'S/DCIM/Camera/b.jpg'}));

      // Neither is an older version of a file that has changed since.
      await a.writeAsString('ONE');
      await a.setLastModified(DateTime(2026, 1, 2));
      expect(await safe(), {'S/Download/c.jpg'});

      // The same path on another phone can be another file.
      await state.backup.turnOff();
      await state.backup.forgetPhone();
      expect(await safe(), isEmpty);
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

    test('takes only new photos, and needs the phone for that', () async {
      await photo('DCIM/Camera/old.jpg', 'old');
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: true);
      await settled();
      expect(state.backup.count, 0);
      await photo('DCIM/Camera/new.jpg', 'new', DateTime(2020));
      await state.backup.runNow();
      expect(await copies(), {'Camera/new.jpg': 'new'});
      await state.backup.turnOff();

      await server.stop();
      await expectLater(
        state.backup.setUp(temp.path, onlyNew: true),
        throwsA(anything),
      );
      expect(state.backup.isOn, isFalse);
      expect(state.backup.folder, pc.path);
    });

    test('keeps the chosen folders, and can change them', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await photo('Pictures/Trip/b.jpg', 'two');
      await photo('WhatsApp/c.jpg', 'three');
      const camera = BackupAlbum(id: 'S/DCIM/Camera', path: 'S/DCIM/Camera');
      const trip = BackupAlbum(id: 'S/Pictures/Trip', path: 'S/Pictures/Trip');
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false, albums: [camera]);
      await settled();
      expect(await copies(), {'Camera/a.jpg': 'one'});

      await state.backup.chooseAlbums([trip]);
      await settled();
      expect(await copies(), {'Camera/a.jpg': 'one', 'Trip/b.jpg': 'two'});
      state.backup.dispose();
      state.client?.close();

      state = PcState(JsonStore(temp.path, 'pc.json'));
      await state.load();
      expect(state.backup.albums!.single.path, trip.path);
      await state.backup.look();
      expect(await copies(), hasLength(2));

      await state.backup.chooseAlbums(null);
      await settled();
      expect(await copies(), hasLength(3));
    });

    test('names a chosen folder that was renamed on the phone', () async {
      await photo('Pictures/Trip/a.jpg', 'one');
      await photo('DCIM/Camera/b.jpg', 'two');
      const albums = [
        BackupAlbum(id: 'S/DCIM/Camera', path: 'S/DCIM/Camera'),
        BackupAlbum(id: 'S/Pictures/Trip', path: 'S/Pictures/Trip'),
      ];
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false, albums: albums);
      await settled();
      expect(state.backup.missing, isEmpty);
      await Directory(p.join(shared.path, 'Pictures', 'Trip'))
          .rename(p.join(shared.path, 'Pictures', 'Bali'));
      await state.backup.runNow();
      expect(state.backup.missing.single.name, 'Trip');
      // A quick look does not take that back.
      await state.backup.look();
      expect(state.backup.missing, hasLength(1));
      await state.backup.chooseAlbums([albums.first]);
      await settled();
      expect(state.backup.missing, isEmpty);
    });

    test('goes on with the old choices when saving fails', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      const camera = BackupAlbum(id: 'S/DCIM/Camera', path: 'S/DCIM/Camera');
      await state.usePhone(phone);
      final store = _Store();
      final backup = BackupState(state, store);
      await backup.setUp(pc.path, onlyNew: false, albums: [camera]);
      await backup.look();
      final other = await Directory(p.join(temp.path, 'other')).create();

      store.isFull = true;
      for (final change in [
        () => backup.chooseAlbums(null),
        () => backup.setUp(other.path, onlyNew: true),
        backup.turnOn,
      ]) {
        await expectLater(change(), throwsA(isA<FileSystemException>()));
        expect(backup.isOn, isTrue);
        expect(backup.albums, [camera]);
        expect(backup.folder, pc.path);
        expect(backup.since, isNull);
        expect(backup.count, 1);
        // It is running again without a restart.
        expect(backup.running, isNotNull);
        await backup.look();
      }
      await photo('DCIM/Camera/b.jpg', 'two');
      await backup.look();
      expect(await copies(), hasLength(2));
      expect(await other.list().isEmpty, isTrue);

      await backup.turnOff().catchError((Object _) {});
      await expectLater(backup.turnOn(), throwsA(isA<FileSystemException>()));
      expect(backup.isOn, isFalse);
      expect(backup.running, isNull);
      backup.dispose();
    });

    test('an album whose cover was deleted keeps its place', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await photo('DCIM/Camera/deleted.jpg', 'two', DateTime(2026, 2));
      gone.add('S/DCIM/Camera/deleted.jpg');
      await state.usePhone(phone);
      final albums = await state.backup.phoneAlbums();
      expect(albums.single.cover.path, 'S/DCIM/Camera/a.jpg');
    });

    test('choosing folders does not turn the backup on', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: true);
      await settled();
      await state.backup.turnOff();
      await state.backup.chooseAlbums(null);
      expect(state.backup.status, BackupStatus.off);
      expect(state.backup.running, isNull);
    });

    test('waits for a yes when the same phone is paired again', () async {
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.backup.forgetPhone();
      await state.usePhone(phone);
      expect(state.backup.status, BackupStatus.otherPhone);
      await state.backup.runNow();
      expect(await copies(), isEmpty);
      // Also after a restart.
      state.backup.dispose();
      state.client?.close();
      state = PcState(JsonStore(temp.path, 'pc.json'));
      await state.load();
      expect(state.backup.status, BackupStatus.otherPhone);
    });

    test('is saved as off before the running round has ended', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(phone);
      state.copier = _Busy();
      final store = _Store();
      final backup = BackupState(state, store);
      await backup.setUp(pc.path, onlyNew: false);
      while (backup.running?.filesTotal == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final done = backup.turnOff();
      expect(store.saved['on'], isFalse);
      expect(backup.running, isNotNull);
      state.copier = null;
      await done;
      expect(await copies(), isEmpty);
      backup.dispose();
    });

    test('a failure is gone once the file was copied', () async {
      await photo('DCIM/Camera/a.jpg', 'one');
      await state.usePhone(phone);
      await state.backup.setUp(pc.path, onlyNew: false);
      await settled();
      state.backup.failed = {
        'S/DCIM/Camera/b.jpg': const BackupFailure('0-0', 'No.'),
        'S/DCIM/Camera/c.jpg': const BackupFailure('0-0', 'No.'),
      };
      await photo('DCIM/Camera/b.jpg', 'two');
      await state.backup.look();
      expect(await copies(), hasLength(2));
      expect(state.backup.failed.keys, ['S/DCIM/Camera/c.jpg']);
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

/// A copy that the person started.
class _Busy implements RunningCopy {
  @override
  final progress = CopyProgress();
  @override
  void cancel() {}
}

/// Remembers the settings instead of writing them.
class _Store extends JsonStore {
  _Store() : super('unused', 'unused.json');

  Map<String, dynamic> saved = const {};
  bool isFull = false;

  @override
  Future<void> write(Map<String, dynamic> value) async {
    if (isFull) throw const FileSystemException('Full');
    saved = value;
  }
}
