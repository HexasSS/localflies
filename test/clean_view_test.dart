import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/cleaning.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/browser.dart';
import 'package:localfiles/pc/clean_view.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:localfiles/pc/phone_scan.dart';
import 'package:material_ui/material_ui.dart';

/// Answers like a phone, without a network.
class _Phone extends PcClient {
  _Phone()
    : super(
        const PairedPhone(
          fingerprint: '',
          name: 'Phone',
          token: '',
          host: '127.0.0.1',
          port: 1,
        ),
      );

  var state = ScanState.done;
  var isOld = false;
  var forgotScan = false;
  var cannotClean = false;
  var trashFails = false;
  final asked = <String>[];
  final files = {
    CleanGroup.large: [
      _file('S/Movies/film.mkv', 900),
      _file('S/DCIM/long.mp4', 300),
    ],
    CleanGroup.whatsapp: [
      _file('S/WhatsApp/Media/clip.mp4', 20),
      _file('S/WhatsApp/Media/note.opus', 1),
    ],
  };

  static RemoteEntry _file(String path, int megabytes) => RemoteEntry(
    path: path,
    isFolder: false,
    size: megabytes * 1000000,
    modified: DateTime(2025),
  );

  @override
  Future<StorageStatus> storageStatus() async {
    if (isOld) throw const FriendlyException('Not found.', status: 404);
    return StorageStatus(
      state: state,
      finished: state == ScanState.done ? DateTime(2026) : null,
      scanned: const {'S': 10},
    );
  }

  @override
  Future<Map<CleanGroup, FolderTotal>> cleanTotals(CleanFilter filter) async {
    if (cannotClean) throw const FriendlyException('Not found.', status: 404);
    if (forgotScan) {
      state = ScanState.none;
      throw const FriendlyException('Scan the phone first.', status: 409);
    }
    return {
      for (final group in CleanGroup.values)
        group: FolderTotal(
          files: files[group]?.length ?? 0,
          bytes: (files[group] ?? []).fold(0, (sum, file) => sum + file.size),
        ),
    };
  }

  @override
  Future<CleanList> cleanFiles(
    CleanGroup group,
    CleanFilter filter, [
    FileKind? kind,
  ]) async {
    asked.add('${group.name} ${filter.megabytes} ${filter.days}');
    final found = files[group] ?? [];
    return CleanList(found, FolderTotal(files: found.length));
  }

  @override
  Future<List<TrashedItem>> listTrash() async => [
    if (trashFails) throw const FriendlyException('Too slow.'),
    TrashedItem(
      id: 'one',
      original: 'S/old.txt',
      trashed: DateTime(2026),
      entry: _file('S/.localfiles-trash/one/item/old.txt', 7),
      fileCount: 1,
    ),
  ];
}

void main() {
  late _Phone phone;
  late Selection selection;
  late PcState state;
  var trashOpened = 0;

  setUp(() {
    phone = _Phone();
    trashOpened = 0;
  });

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(phone.close);
    selection = Selection();
    state = PcState(JsonStore(Directory.systemTemp.path, 'unused.json'))
      ..client = phone;
    final scan = PhoneScan(state);
    addTearDown(scan.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CleanView(
            state: state,
            selection: selection,
            scan: scan,
            onOpenTrash: () => trashOpened++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('nothing is selected until the person does it', (tester) async {
    await show(tester);
    expect(find.text('film.mkv'), findsOneWidget);
    expect(selection.items, isEmpty);

    await tester.tap(find.bySemanticsLabel('Select film.mkv'));
    await tester.pumpAndSettle();
    expect(selection.items.map((file) => file.name), ['film.mkv']);
    await tester.tap(find.text('Select all 2 shown'));
    await tester.pumpAndSettle();
    expect(selection.items.length, 2);
    await tester.tap(find.text('Select none'));
    await tester.pumpAndSettle();
    expect(selection.items, isEmpty);
  });

  testWidgets('another group or filter starts a new selection', (tester) async {
    await show(tester);
    await tester.tap(find.text('Select all 2 shown'));
    await tester.tap(find.text('Over 500 MB'));
    await tester.pumpAndSettle();
    expect(selection.items, isEmpty);

    await tester.tap(find.text('WhatsApp media'));
    await tester.pumpAndSettle();
    expect(phone.asked, ['large 100 30', 'large 500 30', 'whatsapp 500 30']);
    expect(find.textContaining('may no longer open'), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, 'Audio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all 1 shown'));
    expect(selection.items.single.name, 'note.opus');
  });

  testWidgets('a deletion reloads the list', (tester) async {
    await show(tester);
    phone.files[CleanGroup.large]!.removeAt(0);
    state.changes.value++;
    await tester.pumpAndSettle();
    expect(find.text('film.mkv'), findsNothing);
    expect(find.text('long.mp4'), findsOneWidget);
  });

  testWidgets('the trash shows what it would free', (tester) async {
    await show(tester);
    await tester.tap(find.text('7.0 MB to free'));
    expect(trashOpened, 1);
  });

  testWidgets('the page works when the trash cannot be read', (tester) async {
    phone.trashFails = true;
    await show(tester);
    expect(find.text('film.mkv'), findsOneWidget);
    expect(find.text('Trash'), findsNothing);
  });

  testWidgets('a phone without a scan is asked to scan', (tester) async {
    phone.forgotScan = true;
    await show(tester);
    expect(find.text('Scan the phone'), findsOneWidget);
  });

  testWidgets('an older phone app has to be updated', (tester) async {
    phone.isOld = true;
    await show(tester);
    expect(find.textContaining('Update it'), findsOneWidget);
  });

  testWidgets('also when it does know the storage map', (tester) async {
    phone.cannotClean = true;
    await show(tester);
    expect(find.textContaining('Update it'), findsOneWidget);
  });
}
