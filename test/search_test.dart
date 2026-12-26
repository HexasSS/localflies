import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/file_search.dart';
import 'package:localfiles/core/identity.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/phone_server.dart';
import 'package:localfiles/core/shared_tree.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late Map<String, String> roots;

  Future<void> add(String path, int size, [DateTime? changed]) async {
    final file = File(p.join(temp.path, 'phone', path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(size, 0));
    await file.setLastModified(changed ?? DateTime(2026, 6));
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('localfiles');
    roots = {'S': p.join(temp.path, 'phone')};
    await add('DCIM/Holiday Bali.jpg', 3000, DateTime(2024, 3, 5));
    await add('DCIM/bali trip.mp4', 9000, DateTime(2026, 2));
    await add('Documents/Bali budget.pdf', 100, DateTime(2026, 5));
    await add('Documents/Bali/notes.txt', 10);
    await add('.hidden/bali.jpg', 5);
    await add('.localfiles-trash/one/item/bali.jpg', 5);
    // A link out of the shared storage must not be followed.
    final outside = await Directory(p.join(temp.path, 'outside')).create();
    await File(p.join(outside.path, 'bali secret.txt')).writeAsString('x');
    await Link(p.join(roots['S']!, 'link')).create(outside.path);
  });

  tearDown(() => temp.delete(recursive: true));

  List<String> find(SearchQuery query) => [
    for (final entry in searchFiles(roots, query).entries) entry.path,
  ];

  test('finds files and folders by words of their name', () {
    expect(find(const SearchQuery(text: 'BALI', order: SearchOrder.name)), [
      'S/Documents/Bali',
      'S/Documents/Bali budget.pdf',
      'S/DCIM/bali trip.mp4',
      'S/DCIM/Holiday Bali.jpg',
    ]);
    expect(find(const SearchQuery(text: 'bali holiday')), [
      'S/DCIM/Holiday Bali.jpg',
    ]);
  });

  test('narrows by type, size and date, together', () {
    expect(find(const SearchQuery(kind: FileKind.video)), [
      'S/DCIM/bali trip.mp4',
    ]);
    expect(
      find(const SearchQuery(minBytes: 3000, order: SearchOrder.largest)),
      ['S/DCIM/bali trip.mp4', 'S/DCIM/Holiday Bali.jpg'],
    );
    expect(find(const SearchQuery(text: 'bali', maxBytes: 3000)), [
      'S/Documents/Bali budget.pdf',
    ]);
    expect(
      find(
        SearchQuery(
          text: 'bali',
          from: DateTime(2026),
          before: DateTime(2026, 5),
        ),
      ),
      ['S/DCIM/bali trip.mp4'],
    );
  });

  test('sends the first matches and counts all of them', () async {
    for (var i = 0; i < SearchResult.most + 5; i++) {
      await add('many/n$i.bin', i == 7 ? 50 : 1);
    }
    final result = searchFiles(
      roots,
      const SearchQuery(text: '.bin', order: SearchOrder.largest),
    );
    expect(result.total, SearchResult.most + 5);
    expect(result.entries, hasLength(SearchResult.most));
    expect(result.entries.first.name, 'n7.bin');
  });

  test('only a paired PC can search', () async {
    final server = PhoneServer(
      identity: Identity.generate(),
      deviceName: 'Test phone',
      tree: SharedTree(roots),
      albums: (_) async => [],
      media: (filter, offset, limit) async => [],
      thumbnail: (file, size) async => null,
    );
    await server.start(port: 0, address: InternetAddress.loopbackIPv4);
    addTearDown(server.stop);
    server.openPairing();
    final attempt = await PairingAttempt.start(
      host: '127.0.0.1',
      port: server.port,
      pcName: 'Test PC',
    );
    server.acceptPairing();
    final client = PcClient(await attempt.accepted);
    addTearDown(client.close);

    const query = SearchQuery(text: 'bali', kind: FileKind.document);
    final result = await client.search(query);
    expect(result.total, 1);
    expect(result.entries.single.path, 'S/Documents/Bali budget.pdf');
    expect(result.entries.single.size, 100);

    server.removePc(server.paired.single);
    await expectLater(
      client.search(query),
      throwsA(isA<FriendlyException>().having((e) => e.status, 'status', 401)),
    );
  });
}
