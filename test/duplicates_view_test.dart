import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/copier.dart';
import 'package:localfiles/core/duplicates.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/clean_options.dart';
import 'package:localfiles/pc/duplicates_view.dart';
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

  DateTime? finished = DateTime(2026);
  var trashed = <String>[];
  var groups = [
    [_file('S/A/1.bin'), _file('S/B/2.bin'), _file('S/C/3.bin')],
  ];

  static RemoteEntry _file(String path) => RemoteEntry(
    path: path,
    isFolder: false,
    size: 1000000,
    modified: DateTime(2025),
  );

  var isSearching = false;
  var fails = false;

  @override
  Future<StorageStatus> storageStatus() async =>
      StorageStatus(state: ScanState.done, finished: DateTime(2026));

  @override
  Future<List<RemoteEntry>> list(String path) async => [];

  @override
  Future<DuplicateStatus> duplicates() async => fails
      ? throw const FriendlyException('Lost.')
      : DuplicateStatus(
          state: isSearching
              ? ScanState.running
              : finished == null
              ? ScanState.none
              : ScanState.done,
          finished: finished,
          groups: finished == null ? [] : groups,
          extra: FolderTotal(),
        );

  @override
  Future<DuplicateStatus> findDuplicates() {
    isSearching = true;
    return duplicates();
  }

  @override
  Future<List<ChangeResult>> trashDuplicates(List<String> paths) async {
    trashed = paths;
    groups = [
      for (final group in groups)
        [
          for (final file in group)
            if (!paths.contains(file.path)) file,
        ],
    ].where((group) => group.length > 1).toList();
    return [for (final path in paths) ChangeResult(path)];
  }
}

void main() {
  late _Phone phone;
  late PcState state;

  setUp(() => phone = _Phone());

  Future<void> showSearching(
    WidgetTester tester, {
    CleanOrder order = CleanOrder.largest,
    bool thumbnails = false,
  }) async {
    addTearDown(phone.close);
    state = PcState(JsonStore(Directory.systemTemp.path, 'unused.json'))
      ..client = phone;
    final scan = PhoneScan(state);
    addTearDown(scan.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DuplicatesView(
            state: state,
            scan: scan,
            order: order,
            thumbnails: thumbnails,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> show(WidgetTester tester) async {
    await showSearching(tester);
    await tester.pumpAndSettle();
  }

  Finder box(String path) => find.bySemanticsLabel('Delete $path');
  Checkbox at(WidgetTester tester, int index) =>
      tester.widgetList<Checkbox>(find.byType(Checkbox)).elementAt(index);

  testWidgets('all but one are selected, and the last cannot be', (
    tester,
  ) async {
    await show(tester);
    expect(
      [for (var i = 0; i < 3; i++) at(tester, i).value],
      [
        false, true, true, //
      ],
    );
    expect(at(tester, 0).onChanged, isNull);

    // Once another one stays, the first one can go.
    await tester.tap(box('S/B/2.bin'));
    await tester.pumpAndSettle();
    await tester.tap(box('S/A/1.bin'));
    await tester.pumpAndSettle();
    expect(
      [for (var i = 0; i < 3; i++) at(tester, i).value],
      [
        true, false, true, //
      ],
    );
    expect(at(tester, 1).onChanged, isNull);
  });

  testWidgets('deleting asks first', (tester) async {
    await show(tester);
    await tester.tap(find.textContaining('Delete 2 extra files'));
    await tester.pumpAndSettle();
    expect(phone.trashed, isEmpty);
    await tester.tap(find.text('Move to trash'));
    await tester.pumpAndSettle();
    expect(phone.trashed, ['S/B/2.bin', 'S/C/3.bin']);
    expect(find.text('No duplicates found.'), findsOneWidget);
  });

  testWidgets('nothing is deleted while a copy runs', (tester) async {
    await show(tester);
    state
      ..copier = Copier(
        phoneId: '',
        client: () => phone,
        onClash: (_) async => Clash.skip,
      )
      ..notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Delete 2 extra files'));
    await tester.pumpAndSettle();
    expect(find.text('Move to trash'), findsNothing);
  });

  testWidgets('a reload keeps the choice and never selects all', (
    tester,
  ) async {
    await show(tester);
    await tester.tap(box('S/B/2.bin'));
    await tester.pumpAndSettle();
    state.changes.value++;
    await tester.pumpAndSettle();
    expect(
      [for (var i = 0; i < 3; i++) at(tester, i).value],
      [
        false, false, true, //
      ],
    );

    // The two that were to stay are gone, and a new one is there.
    phone.groups = [
      [_Phone._file('S/C/3.bin'), _Phone._file('S/D/4.bin')],
    ];
    await tester.tap(box('S/A/1.bin'));
    state.changes.value++;
    await tester.pumpAndSettle();
    expect(at(tester, 0).value, isTrue);
    expect(at(tester, 1).value, isFalse);
  });

  testWidgets('a search starts when the person asks', (tester) async {
    phone.finished = null;
    await show(tester);
    expect(find.byType(Checkbox), findsNothing);
    await tester.tap(find.text('Find duplicates'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Looking for new files first'), findsOneWidget);

    // The search goes on while another page is open.
    await tester.pumpWidget(const SizedBox());
    phone
      ..isSearching = false
      ..finished = DateTime(2026);
    await show(tester);
    expect(find.byType(Checkbox), findsNWidgets(3));
  });

  testWidgets('a poll that fails does not lose the search', (tester) async {
    phone.isSearching = true;
    await showSearching(tester);
    phone.fails = true;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    phone
      ..fails = false
      ..isSearching = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(3));
  });

  testWidgets('one of each stays among thumbnails too', (tester) async {
    await showSearching(tester, thumbnails: true);
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    expect(find.text('Stays, A'), findsOneWidget);
    expect(
      [for (var i = 0; i < 3; i++) at(tester, i).value],
      [
        false, true, true, //
      ],
    );
    expect(at(tester, 0).onChanged, isNull);
    // A tap on the file itself does not select the last one either.
    await tester.tap(find.text('1.bin'));
    await tester.pumpAndSettle();
    expect(at(tester, 0).value, isFalse);
  });

  test('groups are sorted by the space that they can free', () {
    RemoteEntry file(String path, int size) => RemoteEntry(
      path: path,
      isFolder: false,
      size: size,
      modified: DateTime(2025),
    );
    final many = [for (var i = 0; i < 4; i++) file('S/$i.bin', 10)];
    final two = [file('S/x.bin', 20), file('S/y.bin', 20)];
    expect(CleanOrder.largest.sortGroups([two, many]), [many, two]);
    expect(CleanOrder.smallest.sortGroups([many, two]), [two, many]);
  });
}
