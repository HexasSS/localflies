import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/connection_retry.dart';
import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/duplicates.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:path/path.dart' as p;

Matcher refusedWith(int status) =>
    throwsA(isA<FriendlyException>().having((e) => e.status, 'status', status));

/// Deleting duplicates, and deleting files after copying them to the PC,
/// always through a real connection.
void main() {
  late Directory temp;
  late Directory phone;
  late Directory pc;
  late PhoneServer server;
  late PairedPhone paired;
  late PcClient client;
  final identity = Identity.generate();
  final old = DateTime(2025);

  File onPhone(String path) => File(p.join(phone.path, path));
  File onPc(String name) => File(p.join(pc.path, name));

  /// Writes a file that is large enough to be compared. [mark] is somewhere in
  /// the middle, so that the start and the end are always equal.
  Future<void> put(String path, int mark, {DateTime? modified}) async {
    final bytes = Uint8List(400000)..[200000] = mark;
    final file = onPhone(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    await file.setLastModified(modified ?? old);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    phone = await Directory(p.join(temp.path, 'phone')).create();
    pc = await Directory(p.join(temp.path, 'pc')).create();
    server = PhoneServer(
      identity: identity,
      deviceName: 'Phone',
      tree: SharedTree({'S': phone.path}),
      media: (_, _, _) async => [],
      albums: (_) async => [],
      thumbnail: (_, _) async => null,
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
  });

  tearDown(() async {
    client.close();
    await server.stop();
    await temp.delete(recursive: true);
  });

  Future<DuplicateStatus> search() async {
    var status = await client.findDuplicates();
    while (status.state == ScanState.running) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      status = await client.duplicates();
    }
    expect(status.state, ScanState.done);
    return status;
  }

  List<List<String>> paths(DuplicateStatus status) => [
    for (final group in status.groups) [for (final file in group) file.path],
  ];

  group('duplicates', () {
    test('need the same content, not only the same size', () async {
      await put('Download/a.jpg', 1);
      await put('DCIM/b.jpg', 1);
      await put('DCIM/other.jpg', 2);
      final status = await search();
      // The one from the camera folder is suggested to stay.
      expect(paths(status), [
        ['S/DCIM/b.jpg', 'S/Download/a.jpg'],
      ]);
      expect((status.extra.files, status.extra.bytes), (1, 400000));
      expect(status.bytesTotal, 1200000);
    });

    test('leave small, hidden and backup files out', () async {
      for (final name in ['a', 'b']) {
        await put('$name/.cache', 2);
        await put('$name/msgstore.db.crypt15', 3);
        await onPhone('$name.txt').writeAsBytes(Uint8List(99999));
        await put('Android/media/com.whatsapp/WhatsApp/Backups/$name', 1);
      }
      expect((await search()).groups, isEmpty);
    });

    test('keep the camera file, then the oldest, WhatsApp last', () async {
      await put('Android/media/com.whatsapp/WhatsApp/Media/a.jpg', 1);
      await put('Pictures/new.jpg', 1, modified: DateTime(2026));
      await put('Pictures/old.jpg', 1);
      await put('DCIM/a.jpg', 1, modified: DateTime(2026));
      expect(paths(await search()).single, [
        'S/DCIM/a.jpg',
        'S/Pictures/old.jpg',
        'S/Pictures/new.jpg',
        'S/Android/media/com.whatsapp/WhatsApp/Media/a.jpg',
      ]);
    });

    test('one copy always stays, whatever the PC asks', () async {
      await put('a.jpg', 1);
      await put('b.jpg', 1);
      await put('c.jpg', 1);
      final all = paths(await search()).single;

      final refused = await client.trashDuplicates(all);
      expect(refused.where((result) => result.isDone), isEmpty);
      expect((await client.duplicates()).groups.single.length, 3);

      // One after the other, the last one stays too.
      for (final path in all) {
        final result = (await client.trashDuplicates([path])).single;
        expect(result.isDone, path != all.last);
      }
      expect(await onPhone(all.last.substring(2)).exists(), isTrue);
      expect((await client.duplicates()).groups, isEmpty);
      expect((await client.listTrash()).length, 2);
    });

    test('one copy stays when two requests overlap', () async {
      for (var round = 0; round < 5; round++) {
        await put('a$round.jpg', round + 1);
        await put('b$round.jpg', round + 1);
      }
      final groups = paths(await search());
      await Future.wait([
        client.trashDuplicates([for (final group in groups) group.first]),
        client.trashDuplicates([for (final group in groups) group.last]),
        client.trash(['S/a0.jpg']),
      ]);
      for (var round = 1; round < 5; round++) {
        final left = [
          for (final name in ['a$round.jpg', 'b$round.jpg'])
            if (await onPhone(name).exists()) name,
        ];
        expect(left.length, 1);
      }
    });

    test('files in hidden folders are left alone', () async {
      await put('DCIM/a.jpg', 1);
      await put('Pictures/.app/a.jpg', 1);
      await put('.cache/deep/a.jpg', 1);
      expect((await search()).groups, isEmpty);
    });

    test('stay when the other copy changed since the search', () async {
      await put('a.jpg', 1);
      await put('b.jpg', 1);
      await search();
      await put('b.jpg', 2, modified: DateTime(2026));
      final result = await client.trashDuplicates(['S/a.jpg']);
      expect(result.single.isDone, isFalse);
      expect(await onPhone('a.jpg').exists(), isTrue);
    });

    test('files that are no duplicates cannot be deleted this way', () async {
      await put('a.jpg', 1);
      final result = await client.trashDuplicates(['S/a.jpg']);
      expect(result.single.isDone, isFalse);
      expect(await onPhone('a.jpg').exists(), isTrue);
    });

    test('each search finds files that are new', () async {
      await put('a.jpg', 1);
      expect((await search()).groups, isEmpty);
      await put('b.jpg', 1);
      expect(paths(await search()).single, ['S/a.jpg', 'S/b.jpg']);
    });

    test('a search ends when its scan is cancelled', () async {
      await put('a.jpg', 1);
      await put('b.jpg', 1);
      final starting = server.duplicates.start(server.scanner);
      server.scanner.cancel();
      await starting;
      await Future<void>.delayed(Duration.zero);
      expect((await client.duplicates()).state, ScanState.failed);
      expect((await search()).groups.length, 1);

      final again = server.duplicates.start(server.scanner);
      server.duplicates.cancel();
      await again;
      // What was found before stays.
      final cancelled = await client.duplicates();
      expect((cancelled.state, cancelled.groups.length), (ScanState.done, 1));
    });

    test('need a paired PC', () async {
      await put('a.jpg', 1);
      final stranger = PcClient(
        PairedPhone(
          fingerprint: paired.fingerprint,
          name: paired.name,
          token: 'wrong',
          host: paired.host,
          port: paired.port,
        ),
      );
      addTearDown(stranger.close);
      await expectLater(stranger.duplicates(), refusedWith(401));
      await expectLater(stranger.findDuplicates(), refusedWith(401));
      await expectLater(stranger.cancelDuplicates(), refusedWith(401));
      await expectLater(stranger.hash('S/a.jpg'), refusedWith(401));
      await expectLater(
        stranger.trashDuplicates(['S/a.jpg']),
        refusedWith(401),
      );
      await expectLater(client.hash('S/../../a'), refusedWith(403));
    });
  });

  group('copying and then deleting', () {
    Copier copier({
      Clash clash = Clash.skip,
      void Function(CopyProgress)? onProgress,
    }) => Copier(
      phoneId: paired.fingerprint,
      client: () => client,
      onClash: (_) async => clash,
      verify: true,
      retryDelay: Duration.zero,
      onProgress: onProgress,
    );

    PcState stateWithPhone() =>
        PcState(JsonStore(temp.path, 'state.json'))..client = client;

    test('moves files whose copy is identical', () async {
      await put('a.jpg', 1);
      final (copied, trashed) = await stateWithPhone().copyThenTrash(
        await client.list('S'),
        pc.path,
        (_) async => Clash.skip,
      );
      expect((copied.filesDone, copied.failed.length), (1, 0));
      expect(trashed.single.isDone, isTrue);
      expect((await onPc('a.jpg').readAsBytes())[200000], 1);
      expect(await onPhone('a.jpg').exists(), isFalse);
      expect((await client.listTrash()).single.original, 'S/a.jpg');
    });

    test('a damaged copy is thrown away and the file stays', () async {
      await put('a.jpg', 1);
      final damaged = copier(
        onProgress: (progress) {
          if (!progress.isChecking) return;
          final part = pc.listSync().single as File;
          part.writeAsBytesSync(part.readAsBytesSync()..[5] = 9);
        },
      );
      final result = await damaged.copy(await client.list('S'), pc.path);
      expect(result.failed.single, contains('not identical'));
      expect(damaged.verified, isEmpty);
      expect(await pc.list().toList(), isEmpty);
    });

    test('cancelling a check is quick, on the phone too', () async {
      // Large enough to take seconds to hash. The PC has it already, so nothing
      // needs to be copied first.
      for (final file in [onPhone('long.mp4'), onPc('long.mp4')]) {
        final open = await file.open(mode: FileMode.write);
        await open.truncate(1500000000);
        await open.close();
      }
      final copying = copier();
      final ended = expectLater(
        copying.copy(await client.list('S'), pc.path),
        throwsA(isA<CopyCancelled>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.hashing, 1);
      final sinceCancel = Stopwatch()..start();
      copying.cancel();
      await ended;
      expect(sinceCancel.elapsedMilliseconds, lessThan(1000));
      // The phone notices that nobody waits any more.
      while (server.hashing > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(sinceCancel.elapsedMilliseconds, lessThan(3000));
      expect(await onPc('long.mp4').exists(), isTrue);
    });

    test('cancelling a check leaves nothing behind', () async {
      await put('a.jpg', 1);
      late final Copier copying;
      copying = copier(
        onProgress: (progress) {
          if (progress.isChecking) copying.cancel();
        },
      );
      await expectLater(
        copying.copy(await client.list('S'), pc.path),
        throwsA(isA<CopyCancelled>()),
      );
      expect(await pc.list().toList(), isEmpty);
    });

    test('an error during the check leaves nothing behind', () async {
      await put('a.jpg', 1);
      final failing = copier(
        onProgress: (progress) {
          if (progress.isChecking) onPhone('a.jpg').deleteSync();
        },
      );
      final result = await failing.copy(await client.list('S'), pc.path);
      expect(result.failed.length, 1);
      expect(await pc.list().toList(), isEmpty);
    });

    test('a lost connection keeps what arrived', () async {
      await put('a.jpg', 1);
      final away = PcClient(paired.at('127.0.0.1', 1));
      addTearDown(away.close);
      var isAway = false;
      final cut = Copier(
        phoneId: paired.fingerprint,
        client: () => isAway ? away : client,
        onClash: (_) async => Clash.skip,
        verify: true,
        retryDelay: Duration.zero,
        onProgress: (progress) {
          if (progress.isChecking) isAway = true;
        },
      );
      await expectLater(
        cut.copy(await client.list('S'), pc.path),
        throwsA(isA<ConnectionLostException>()),
      );
      expect((await pc.list().toList()).single.path, endsWith('.part'));
      final result = await copier().copy(await client.list('S'), pc.path);
      expect(result.filesDone, 1);
      expect((await pc.list().toList()).single.path, onPc('a.jpg').path);
    });

    test('the PC stays busy until the originals are in the trash', () async {
      await put('a.jpg', 1);
      final state = stateWithPhone();
      final busy = <bool>[];
      state.changes.addListener(() => busy.add(state.copier != null));
      await state.copyThenTrash(
        await client.list('S'),
        pc.path,
        (_) async => Clash.skip,
      );
      expect(busy, [true]);
      expect(state.copier, isNull);
    });

    test('files with one name are recognized when copied again', () async {
      await put('a/x.jpg', 1);
      await put('b/x.jpg', 2);
      final files = [...await client.list('S/a'), ...await client.list('S/b')];
      await copier().copy(files, pc.path);
      final again = copier();
      await again.copy(files, pc.path);
      expect(again.verified.length, 2);
      expect((await pc.list().toList()).length, 2);
      expect((await onPc('x (1).jpg').readAsBytes())[200000], 2);
    });

    test('skipped files stay on the phone', () async {
      await put('a.jpg', 1);
      await onPc('a.jpg').writeAsString('something else');
      final (copied, trashed) = await stateWithPhone().copyThenTrash(
        await client.list('S'),
        pc.path,
        (_) async => Clash.skip,
      );
      expect((copied.skipped, trashed.length), (1, 0));
      expect(await onPhone('a.jpg').exists(), isTrue);
      expect(await onPc('a.jpg').readAsString(), 'something else');
    });

    test('a file that was copied before is not copied again', () async {
      await put('a.jpg', 1);
      final files = await client.list('S');
      await copier().copy(files, pc.path);
      final again = copier();
      final result = await again.copy(files, pc.path);
      expect((result.filesDone, result.skipped), (1, 0));
      expect(again.verified.keys, ['S/a.jpg']);
      expect((await pc.list().toList()).length, 1);
    });

    test('cancelling deletes nothing', () async {
      await put('a.jpg', 1);
      await put('b.jpg', 2);
      final state = stateWithPhone();
      state.addListener(() {
        final copier = state.copier;
        if (copier != null && copier.progress.filesDone == 1) copier.cancel();
      });
      await expectLater(
        state.copyThenTrash(
          await client.list('S'),
          pc.path,
          (_) async => Clash.skip,
        ),
        throwsA(isA<CopyCancelled>()),
      );
      expect(await client.listTrash(), isEmpty);
      expect((await client.list('S')).length, 2);
    });

    test('a file that changes after the check stays', () async {
      await put('a.jpg', 1);
      final checked = copier();
      await checked.copy(await client.list('S'), pc.path);
      await put('a.jpg', 3, modified: DateTime(2026));
      final result = await client.trash(
        checked.verified.keys.toList(),
        versions: checked.verified,
      );
      expect(result.single.isDone, isFalse);
      expect(await onPhone('a.jpg').exists(), isTrue);
    });
  });
}
