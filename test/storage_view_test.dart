import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/browser.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:localfiles/pc/phone_scan.dart';
import 'package:localfiles/pc/storage_view.dart';
import 'package:material_ui/material_ui.dart';

/// Answers like a phone, without a network.
class FakeClient extends PcClient {
  FakeClient()
    : super(
        const PairedPhone(
          fingerprint: '',
          name: 'Phone',
          token: '',
          host: '127.0.0.1',
          port: 1,
        ),
      );

  ScanState state = ScanState.done;
  DateTime finished = DateTime(2026);
  final opened = <String>[];

  @override
  Future<StorageStatus> storageStatus() async => StorageStatus(
    state: state,
    finished: finished,
    scanned: const {'Internal storage': 10},
  );

  @override
  Future<StorageStatus> scanStorage() {
    state = ScanState.running;
    return storageStatus();
  }

  @override
  Future<List<StorageEntry>> storageFolder(String path) async {
    opened.add(path);
    StorageEntry folder(String name, {int bytes = 0, bool closed = false}) =>
        StorageEntry(
          entry: RemoteEntry(path: '$path/$name', isFolder: true),
          bytes: bytes,
          files: 1,
          closed: closed,
          unscanned: name == 'New',
        );
    return [
      folder('DCIM', bytes: 10),
      folder('data', closed: true),
      folder('New'),
    ];
  }
}

void main() {
  late FakeClient client;
  late Selection selection;
  late PcState state;

  Future<void> show(WidgetTester tester) async {
    client = FakeClient();
    addTearDown(client.close);
    selection = Selection();
    state = PcState(JsonStore(Directory.systemTemp.path, 'unused.json'))
      ..client = client;
    final scan = PhoneScan(state);
    addTearDown(scan.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StorageView(state: state, selection: selection, scan: scan),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a scan that ends keeps what is selected', (tester) async {
    await show(tester);
    await tester.tap(find.text('Scan again'));
    await tester.pump();
    selection.toggle(const RemoteEntry(path: 'photo.jpg', isFolder: false));
    client
      ..state = ScanState.done
      ..finished = DateTime(2027);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.textContaining('2027'), findsOneWidget);
    expect(selection.items.length, 1);

    // Going to another folder does start a new selection.
    await tester.tap(find.widgetWithText(ListTile, 'DCIM'));
    await tester.pumpAndSettle();
    expect(selection.items, isEmpty);
  });

  testWidgets('a change reloads the list and keeps what is selected', (
    tester,
  ) async {
    await show(tester);
    selection.toggle(const RemoteEntry(path: 'photo.jpg', isFolder: false));
    state.changes.value++;
    await tester.pumpAndSettle();
    expect(client.opened, ['Internal storage', 'Internal storage']);
    expect(selection.items.length, 1);
  });

  testWidgets('closed and new folders never look empty', (tester) async {
    await show(tester);
    expect(find.text('Closed by Android'), findsOneWidget);
    expect(find.text('Not in the last scan'), findsOneWidget);
    expect(find.text('Size unknown'), findsNWidgets(2));
    expect(find.text('0 B'), findsNothing);

    await tester.tap(find.text('data'));
    await tester.pumpAndSettle();
    expect(client.opened, ['Internal storage']);
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    expect(client.opened.last, 'Internal storage/New');
  });
}
