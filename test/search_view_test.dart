import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/file_search.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/storage_scan.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/browser.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:localfiles/pc/search_view.dart';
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

  final asked = <SearchQuery>[];
  var found = [
    RemoteEntry(
      path: 'S/Documents/budget.pdf',
      isFolder: false,
      size: 2000,
      modified: DateTime(2026),
    ),
  ];

  @override
  Future<SearchResult> search(SearchQuery query, {Future<void>? stop}) async {
    asked.add(query);
    return SearchResult(found, found.length);
  }
}

void main() {
  testWidgets('searches when asked and again after a change', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final phone = _Phone();
    addTearDown(phone.close);
    final selection = Selection();
    final state = PcState(JsonStore(Directory.systemTemp.path, 'unused.json'))
      ..client = phone;
    final shown = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchView(
            state: state,
            selection: selection,
            onShowFolder: shown.add,
          ),
        ),
      ),
    );
    expect(phone.asked, isEmpty);

    await tester.enterText(find.byType(TextField), ' budget ');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(phone.asked.single.text, 'budget');
    expect(find.text('1 item found'), findsOneWidget);

    await tester.tap(find.text('budget.pdf'));
    await tester.pumpAndSettle();
    expect(selection.items.single.path, 'S/Documents/budget.pdf');
    await tester.tap(find.byTooltip('Show in Files'));
    expect(shown, ['S/Documents']);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Documents'));
    await tester.pumpAndSettle();
    expect(phone.asked.last.kind, FileKind.document);
    expect(selection.items, isEmpty);

    // What a listed folder holds is not selected a second time.
    phone.found = [
      RemoteEntry(path: 'S/Bali', isFolder: true, modified: DateTime(2026)),
      RemoteEntry(
        path: 'S/Bali/bali.txt',
        isFolder: false,
        modified: DateTime(2026),
      ),
    ];
    state.changes.value++;
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all 2 shown'));
    await tester.pumpAndSettle();
    expect(selection.items.map((entry) => entry.path), ['S/Bali']);
    // Nor are a folder and a file inside it ticked together.
    await tester.tap(find.bySemanticsLabel('Select bali.txt'));
    await tester.pumpAndSettle();
    expect(selection.items.map((entry) => entry.path), ['S/Bali/bali.txt']);
    await tester.tap(find.bySemanticsLabel('Select Bali'));
    await tester.pumpAndSettle();
    expect(selection.items.map((entry) => entry.path), ['S/Bali']);
    selection.clear();

    phone.found = [];
    state.changes.value++;
    await tester.pumpAndSettle();
    expect(phone.asked, hasLength(4));
    expect(find.text('Nothing was found.'), findsOneWidget);
  });
}
