import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/cleaning.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/pc/treemap.dart';
import 'package:path/path.dart' as p;

Matcher refusedWith(int status) =>
    throwsA(isA<FriendlyException>().having((e) => e.status, 'status', status));

void main() {
  late Directory temp;
  late Directory shared;
  late Map<String, String> roots;
  final identity = Identity.generate();

  Future<void> put(String path, int size) async {
    final file = File(p.joinAll([shared.path, ...path.split('/')]));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(Uint8List(size));
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    shared = await Directory(p.join(temp.path, 'phone')).create();
    roots = {'Internal storage': shared.path};
    await put('DCIM/Camera/a.jpg', 300);
    await put('DCIM/Camera/b.mp4', 5000);
    await put('DCIM/.thumbnails/c.jpg', 40);
    await put('Download/app.apk', 900);
    await put('Android/media/com.whatsapp/note.opus', 70);
    await Directory(p.join(shared.path, 'Android', 'data')).create();
  });

  tearDown(() => temp.delete(recursive: true));

  group('scanning', () {
    test('adds up folders, hidden ones too', () {
      final result = scanFolders(roots);
      final dcim = result.folders['Internal storage/DCIM']!;
      expect((dcim.bytes, dcim.files), (5340, 3));
      expect(result.folders['Internal storage']!.bytes, 6310);
      expect(result.folders['Internal storage/DCIM/.thumbnails']!.bytes, 40);
    });

    test('says which folders Android keeps closed', () {
      final folders = scanFolders(roots).folders;
      expect(folders['Internal storage/Android/data']!.closed, isTrue);
      expect(folders['Internal storage/Android/media']!.closed, isFalse);
    });

    test('counts the trash apart from the files', () async {
      await put('.localfiles-trash/1/item/old.mp4', 7000);
      final result = scanFolders(roots);
      expect(result.trash, {'Internal storage': 7000});
      expect(result.folders['Internal storage']!.bytes, 6310);
      expect(result.largest(null).first.name, 'b.mp4');
    });

    test('sorts the largest files and groups them by kind', () {
      final result = scanFolders(roots);
      expect(result.largest(null).map((file) => file.name), [
        'b.mp4', 'app.apk', 'a.jpg', 'note.opus', 'c.jpg', //
      ]);
      expect(result.largest(FileKind.app).single.size, 900);
      expect(result.kinds[FileKind.photo]!.files, 2);
      expect(result.largest(FileKind.archive), isEmpty);
    });

    test('keeps only the largest files when there are many', () async {
      final many = Directory(p.join(shared.path, 'many'))..createSync();
      for (var size = 1; size <= 2100; size++) {
        File(p.join(many.path, '$size.txt')).writeAsBytesSync(Uint8List(size));
      }
      final largest = scanFolders(roots).largest(FileKind.document);
      expect(largest.length, StorageScanner.largestCount);
      expect(largest.first.size, 2100);
      expect(largest.last.size, 1101);
    });

    test('does not follow links out of the shared folders', () async {
      await File(p.join(temp.path, 'secret.bin')).writeAsBytes(Uint8List(9999));
      await Link(p.join(shared.path, 'out')).create(temp.path);
      await Link(p.join(shared.path, 'loop')).create(shared.path);
      expect(scanFolders(roots).folders['Internal storage']!.bytes, 6310);
    }, skip: Platform.isWindows ? 'Links need extra rights there' : false);

    test('cancelling keeps the earlier result', () async {
      final scanner = StorageScanner(roots);
      await scanner.start();
      scanner.cancel();
      expect(scanner.state, ScanState.none);
      await scanner.start();
      while (scanner.state == ScanState.running) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(scanner.state, ScanState.done);
      final first = scanner.result;
      await scanner.start();
      scanner.cancel();
      expect((scanner.state, scanner.result), (ScanState.done, first));
    });
  });

  group('groups of files to clean up', () {
    Set<CleanGroup> groups(String path, {int megabytes = 1}) {
      final file = RemoteEntry(
        path: 'Internal storage/$path',
        isFolder: false,
        size: megabytes * 1000000,
      );
      return cleanGroupsOf(file, FileKind.of(file));
    }

    test('chats and their backups are never suggested', () {
      for (final path in [
        'Android/media/com.whatsapp/WhatsApp/Databases/msgstore.db.crypt14',
        'Android/media/com.whatsapp/WhatsApp/Backups/stickers.zip',
        'Android/media/com.whatsapp/backup.apk',
        'Android/media/com.whatsapp.w4b/WhatsApp Business/Databases/a.crypt14',
        'WhatsApp/Databases/msgstore.db.crypt14',
        'WhatsApp Business/Backups/a.zip',
        'Documents/Old phone/WhatsApp/Databases/msgstore.db.crypt14',
        'Download/msgstore-2026-01-01.1.db.crypt15',
        'Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images/Sent/.nomedia',
      ]) {
        expect(groups(path, megabytes: 900), isEmpty, reason: path);
      }
    });

    test('files are found where phones keep them', () {
      expect(groups('Pictures/Screenshots/a.png'), {CleanGroup.screenshots});
      expect(groups('DCIM/Screen Recordings/a.mp4', megabytes: 60), {
        CleanGroup.screenshots,
        CleanGroup.large,
      });
      expect(groups('Movies/screen-20260101-120000.mp4'), {
        CleanGroup.screenshots,
      });
      expect(groups('Documents/screenshots.pdf'), isEmpty);
      expect(groups('Download/a.pdf'), {CleanGroup.downloads});
      expect(groups('Documents/Download/a.pdf'), isEmpty);
      expect(groups('Download/a.apk'), {CleanGroup.installers});
      expect(groups('DCIM/Camera/a.jpg'), isEmpty);
      for (final path in [
        'Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Video/a.mp4',
        'Android/media/com.whatsapp.w4b/WhatsApp Business/Media/a.jpg',
        'WhatsApp/Media/a.opus',
      ]) {
        expect(groups(path), {CleanGroup.whatsapp}, reason: path);
      }
      // A folder that only has the name.
      expect(groups('Download/WhatsApp/a.pdf'), {CleanGroup.downloads});
    });

    test('size and age decide what is large and old', () {
      final now = DateTime(2026, 12, 26);
      final file = RemoteEntry(
        path: 'a',
        isFolder: false,
        size: 100000000,
        modified: DateTime(2026, 11, 20),
      );
      bool matches(CleanGroup group, CleanFilter filter) =>
          filter.matches(group, file, now);
      const usual = CleanFilter();
      expect(matches(CleanGroup.large, usual), isTrue);
      expect(
        matches(CleanGroup.large, const CleanFilter(megabytes: 101)),
        isFalse,
      );
      expect(matches(CleanGroup.downloads, usual), isTrue);
      expect(
        matches(CleanGroup.screenshots, const CleanFilter(days: 90)),
        isFalse,
      );
      // The other groups have an age of their own, at first any.
      final old = usual.withDays(CleanGroup.whatsapp, 90);
      expect((old.days, old.otherDays), (30, 90));
      expect(matches(CleanGroup.whatsapp, usual), isTrue);
      expect(matches(CleanGroup.whatsapp, old), isFalse);
      expect(matches(CleanGroup.large, old), isFalse);
      expect(matches(CleanGroup.downloads, old), isTrue);
      expect(usual.withDays(CleanGroup.downloads, 90).otherDays, 0);
      final sent = CleanFilter.fromQuery(old.toQuery());
      expect((sent.megabytes, sent.days, sent.otherDays), (100, 30, 90));
      // Without a date, nobody knows that it is old.
      const undated = RemoteEntry(path: 'a', isFolder: false);
      expect(usual.matches(CleanGroup.downloads, undated, now), isFalse);
    });
  });

  test('real paths are recognized when the storage itself is a link', () {
    final link = Link(p.join(temp.path, 'sdcard'))..createSync(shared.path);
    final tree = SharedTree({'Internal storage': link.path});
    for (final root in [link.path, shared.resolveSymbolicLinksSync()]) {
      expect(
        tree.toRemote(p.join(root, 'DCIM', 'gone.jpg')),
        'Internal storage/DCIM/gone.jpg',
      );
    }
    expect(tree.toRemote(p.join(temp.path, 'secret')), isNull);
  }, skip: Platform.isWindows ? 'Links need extra rights there' : false);

  group('over the network', () {
    late PhoneServer server;
    late PairedPhone phone;
    late PcClient client;

    setUp(() async {
      server = PhoneServer(
        identity: identity,
        deviceName: 'Test phone',
        tree: SharedTree(roots),
        media: (filter, offset, limit) async => [],
        albums: (_) async => [],
        thumbnail: (file, size) async => null,
        space: () async => {'Internal storage': (total: 9000, free: 1000)},
      );
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      server.openPairing();
      final attempt = await PairingAttempt.start(
        host: '127.0.0.1',
        port: server.port,
        pcName: 'Test PC',
      );
      server.acceptPairing();
      phone = await attempt.accepted;
      client = PcClient(phone);
    });

    tearDown(() async {
      client.close();
      await server.stop();
    });

    Future<StorageStatus> scan() async {
      var status = await client.scanStorage();
      while (status.state == ScanState.running) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        status = await client.storageStatus();
      }
      return status;
    }

    test('a scan reaches the PC, largest first', () async {
      expect((await client.storageStatus()).state, ScanState.none);
      final status = await scan();
      expect(status.state, ScanState.done);
      expect((status.files, status.bytes), (5, 6310));
      expect(status.volumes['Internal storage'], (total: 9000, free: 1000));
      expect(status.scanned['Internal storage'], 6310);
      expect(status.kinds[FileKind.video]!.bytes, 5000);

      final top = await client.storageFolder('');
      expect((top.single.bytes, top.single.files), (6310, 5));
      final folders = await client.storageFolder('Internal storage');
      expect(folders.map((folder) => folder.entry.name), [
        'DCIM', 'Download', 'Android', //
      ]);
      expect((await client.largestFiles()).first.name, 'b.mp4');
      expect((await client.largestFiles(FileKind.photo)).length, 2);

      final biggest = (await client.largestFiles()).first;
      await client.trash([biggest.path]);
      expect(
        (await client.largestFiles()).map((file) => file.path),
        isNot(contains(biggest.path)),
      );
    });

    test('suggestions follow what happens to the files', () async {
      const any = CleanFilter(days: 0);
      Future<List<String>> names(CleanGroup group) async => [
        for (final file in (await client.cleanFiles(group, any)).files)
          file.name,
      ];
      await put('Download/old.pdf', 400);
      await put('Download/other.pdf', 500);
      await scan();
      expect(await names(CleanGroup.downloads), ['other.pdf', 'old.pdf']);
      expect(await names(CleanGroup.installers), ['app.apk']);
      final photos = await client.cleanFiles(
        CleanGroup.downloads,
        any,
        FileKind.photo,
      );
      expect((photos.files.length, photos.total.files), (0, 0));
      final oldApps = await client.cleanFiles(
        CleanGroup.installers,
        const CleanFilter(otherDays: 30),
      );
      expect((oldApps.files.length, oldApps.total.files), (0, 0));
      final totals = await client.cleanTotals(any);
      expect(totals.keys, CleanGroup.values);
      final downloads = totals[CleanGroup.downloads]!;
      expect((downloads.files, downloads.bytes), (2, 900));
      // By default, only files older than 30 days.
      final old = await client.cleanFiles(
        CleanGroup.downloads,
        const CleanFilter(),
      );
      expect((old.files.length, old.total.files), (0, 0));

      // The folder goes to the trash, and with it what is inside.
      await client.trash(['Internal storage/Download']);
      expect(await names(CleanGroup.downloads), isEmpty);
      expect(await names(CleanGroup.installers), isEmpty);
      expect((await client.cleanTotals(any))[CleanGroup.downloads]!.files, 0);
      await client.restore([(await client.listTrash()).single.id]);
      expect(await names(CleanGroup.downloads), ['other.pdf', 'old.pdf']);

      // Another app changes one file and removes one.
      await put('Download/other.pdf', 501);
      await File(p.join(shared.path, 'Download', 'app.apk')).delete();
      expect(await names(CleanGroup.downloads), ['old.pdf']);
      expect(await names(CleanGroup.installers), isEmpty);
    });

    test('a file that comes back into a new folder is suggested', () async {
      const any = CleanFilter(days: 0);
      Future<CleanList> downloads() =>
          client.cleanFiles(CleanGroup.downloads, any);
      const folder = 'Internal storage/Download';
      await put('Download/a.pdf', 400);
      await put('Download/b.pdf', 500);
      await scan();
      await client.trash(['$folder/a.pdf']);
      await client.trash([folder]);
      await client.createFolder('Internal storage', 'Download');
      final item = (await client.listTrash()).singleWhere(
        (item) => item.original == '$folder/a.pdf',
      );
      await client.restore([item.id]);
      final list = await downloads();
      expect(list.files.map((file) => file.name), ['a.pdf']);
      expect((list.total.files, list.total.bytes), (1, 400));
    });

    test('a file that grew is still among the largest', () async {
      await put('Download/a.pdf', 400);
      await scan();
      await put('Download/a.pdf', 9000);
      await client.cleanTotals(const CleanFilter(days: 0));
      final largest = (await client.largestFiles()).map((file) => file.name);
      expect(largest, contains('a.pdf'));
    });

    test('totals leave out what other apps removed', () async {
      const any = CleanFilter(days: 0);
      await put('Download/a.pdf', 400);
      await put('Download/b.pdf', 500);
      await scan();
      await File(p.join(shared.path, 'Download', 'b.pdf')).delete();
      for (var i = 0; i < 2; i++) {
        final total = (await client.cleanTotals(any))[CleanGroup.downloads]!;
        expect((total.files, total.bytes), (1, 400));
      }
    });

    test('suggestions need a scan', () async {
      const usual = CleanFilter();
      await expectLater(client.cleanTotals(usual), refusedWith(409));
      await expectLater(
        client.cleanFiles(CleanGroup.large, usual),
        refusedWith(409),
      );
    });

    test('folders are refused before a scan and outside the share', () async {
      expect(client.storageFolder(''), refusedWith(409));
      expect(client.largestFiles(), refusedWith(409));
      await scan();
      expect(client.storageFolder('Internal storage/../..'), refusedWith(403));
    });

    test('a folder newer than the scan has an unknown size', () async {
      await scan();
      await put('New/big.mp4', 8000);
      final folders = await client.storageFolder('Internal storage');
      final added = folders.singleWhere((folder) => folder.entry.name == 'New');
      expect((added.unscanned, added.isSizeKnown), (true, false));
      expect(folders.where((folder) => folder.unscanned).length, 1);
      await scan();
      final again = await client.storageFolder('Internal storage');
      expect(again.first.bytes, 8000);
      expect(again.first.isSizeKnown, isTrue);
    });

    test('a folder Android keeps closed is refused, not empty', () async {
      await scan();
      final android = await client.storageFolder('Internal storage/Android');
      final data = android.singleWhere((folder) => folder.closed);
      expect(data.entry.name, 'data');
      expect(client.storageFolder(data.entry.path), refusedWith(403));
    });

    test('every storage request needs a paired PC', () async {
      final stranger = PcClient(
        PairedPhone(
          fingerprint: phone.fingerprint,
          name: phone.name,
          token: 'wrong',
          host: phone.host,
          port: phone.port,
        ),
      );
      addTearDown(stranger.close);
      await expectLater(stranger.storageStatus(), refusedWith(401));
      await expectLater(stranger.scanStorage(), refusedWith(401));
      await expectLater(stranger.cancelStorageScan(), refusedWith(401));
      await expectLater(stranger.storageFolder(''), refusedWith(401));
      await expectLater(stranger.largestFiles(), refusedWith(401));
      const usual = CleanFilter();
      await expectLater(stranger.cleanTotals(usual), refusedWith(401));
      await expectLater(
        stranger.cleanFiles(CleanGroup.large, usual),
        refusedWith(401),
      );
      expect(server.scanner.state, ScanState.none);
    });
  });

  test('treemap boxes fill the area in proportion', () {
    const area = Rect.fromLTWH(0, 0, 600, 400);
    final values = [60.0, 25.0, 10.0, 4.0, 1.0];
    final boxes = squarify(values, area);
    for (final (index, box) in boxes.indexed) {
      expect(box.width * box.height, closeTo(2400 * values[index], 1));
      expect(area.inflate(0.01).contains(box.topLeft), isTrue);
      expect(area.inflate(0.01).contains(box.bottomRight), isTrue);
      for (final other in boxes.skip(index + 1)) {
        final shared = box.deflate(0.01).intersect(other);
        expect(shared.width > 0 && shared.height > 0, isFalse);
      }
    }
  });
}
