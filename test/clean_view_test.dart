import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/cleaning.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/backup_state.dart';
import 'package:localfiles/pc/browser.dart';
import 'package:localfiles/pc/clean_view.dart';
import 'package:localfiles/pc/entry_tile.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:localfiles/pc/phone_scan.dart';
import 'package:material_ui/material_ui.dart';

class _Backup extends BackupState {
  _Backup(super.pc, super.store);

  var copies = <String>{};

  /// Holds the answer back.
  Completer<void>? hold;

  @override
  Future<Set<String>> findCopies(List<RemoteEntry> files) async {
    await hold?.future;
    return {
      for (final file in files)
        if (copies.contains(file.path)) file.path,
    };
  }
}

class _State extends PcState {
  _State(super.store);

  late final _own = _Backup(
    this,
    JsonStore(Directory.systemTemp.path, 'unused.json'),
  );

  @override
  _Backup get backup => _own;
}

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
  var knowsAges = true;
  var trashFails = false;
  final asked = <String>[];
  (FileKind?, int)? askedFor;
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

  static RemoteEntry _file(String path, int megabytes, [int year = 2025]) =>
      RemoteEntry(
        path: path,
        isFolder: false,
        size: megabytes * 1000000,
        modified: DateTime(year),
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
    askedFor = (kind, filter.daysOf(group));
    if (!knowsAges && filter.otherDays > 0) {
      throw const FriendlyException('Update the app.');
    }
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
  late _State state;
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
    state = _State(JsonStore(Directory.systemTemp.path, 'unused.json'))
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
    await tester.tap(find.text('All types'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Audio').last);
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

  testWidgets('files can be sorted, which keeps the selection', (tester) async {
    phone.files[CleanGroup.large] = [
      _Phone._file('S/b.mkv', 900, 2024),
      _Phone._file('S/C.mkv', 300, 2023),
      _Phone._file('S/a.mkv', 200, 2025),
    ];
    await show(tester);
    List<String> names() => [
      for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
        (tile.title! as Text).data!,
    ];
    expect(names(), ['b.mkv', 'C.mkv', 'a.mkv']);
    await tester.tap(find.bySemanticsLabel('Select C.mkv'));

    var shown = 'Largest first';
    for (final (order, expected) in [
      ('Smallest first', ['a.mkv', 'C.mkv', 'b.mkv']),
      ('Newest first', ['a.mkv', 'b.mkv', 'C.mkv']),
      ('Oldest first', ['C.mkv', 'b.mkv', 'a.mkv']),
      ('By name', ['a.mkv', 'b.mkv', 'C.mkv']),
    ]) {
      await tester.tap(find.text(shown));
      await tester.pumpAndSettle();
      await tester.tap(find.text(order).last);
      await tester.pumpAndSettle();
      expect(names(), expected);
      shown = order;
    }
    expect(selection.items.single.name, 'C.mkv');
  });

  testWidgets('files can be shown and selected as thumbnails', (tester) async {
    await show(tester);
    await tester.tap(find.byTooltip('Show thumbnails'));
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    expect(find.text('900 MB, 2025-01-01'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Select film.mkv'));
    await tester.pumpAndSettle();
    expect(selection.items.single.name, 'film.mkv');

    // The choice goes along to the other groups.
    await tester.tap(find.text('WhatsApp media'));
    await tester.pumpAndSettle();
    expect(find.text('clip.mp4'), findsOneWidget);
    expect(find.byType(ListTile), findsNothing);
    await tester.tap(find.byTooltip('Show as list'));
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNWidgets(2));
  });

  testWidgets('age and type narrow the list together', (tester) async {
    await show(tester);
    await tester.tap(find.text('All types'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Videos').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all 2 shown'));
    await tester.tap(find.text('Any age'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Over 6 months').last);
    await tester.pumpAndSettle();
    expect(phone.askedFor, (FileKind.video, 182));
    expect(selection.items, isEmpty);

    // Screenshots keep their own age, and every group starts with all types.
    await tester.tap(find.text('Screenshots'));
    await tester.pumpAndSettle();
    expect(phone.askedFor, (null, 30));
    await tester.tap(find.text('App installers'));
    await tester.pumpAndSettle();
    expect(phone.askedFor, (null, 182));
    expect(find.text('All types'), findsNothing);
  });

  void comeBack(WidgetTester tester) {
    for (final now in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(now);
    }
  }

  testWidgets('the mark of an open file goes too', (tester) async {
    phone.files[CleanGroup.large] = [_Phone._file('S/a.jpg', 200)];
    await show(tester);
    state.backup.copies = {'S/a.jpg'};
    comeBack(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('a.jpg'));
    // The photo itself never loads here, so its spinner never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final mark = find.descendant(
      of: find.byType(AppBar),
      matching: find.byType(BackedUpMark),
    );
    expect(mark, findsOneWidget);

    // Not even while the check runs.
    final hold = state.backup.hold = Completer<void>();
    comeBack(tester);
    await tester.pump();
    expect(mark, findsNothing);
    state.backup.copies = {};
    hold.complete();
    await tester.pump();
    await tester.pump();
    expect(mark, findsNothing);
  });

  testWidgets('an age that the phone does not know can be undone', (
    tester,
  ) async {
    phone.knowsAges = false;
    await show(tester);
    await tester.tap(find.text('Any age'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Over a year').last);
    await tester.pumpAndSettle();
    expect(find.text('Update the app.'), findsOneWidget);
    await tester.tap(find.text('Over a year'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Any age').last);
    await tester.pumpAndSettle();
    expect(find.text('film.mkv'), findsOneWidget);
  });

  testWidgets('a mark goes when its copy is gone', (tester) async {
    await show(tester);
    final mark = find.byType(BackedUpMark);
    expect(mark, findsNothing);
    state.backup.copies = {'S/Movies/film.mkv'};
    comeBack(tester);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'film.mkv'),
        matching: mark,
      ),
      findsOneWidget,
    );
    expect(mark, findsOneWidget);
    await tester.tap(find.byTooltip('Show thumbnails'));
    await tester.pumpAndSettle();
    expect(mark, findsOneWidget);

    state.backup.copies = {};
    comeBack(tester);
    await tester.pumpAndSettle();
    expect(mark, findsNothing);
  });
}
