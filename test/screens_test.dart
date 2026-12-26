import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/browser.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:material_ui/material_ui.dart';

/// The PC's screens for changing files, against a phone that only remembers
/// what it was asked. The changes themselves are in changes_test.dart.
class _Phone implements PcClient {
  final folders = <String, List<RemoteEntry>>{
    '': [const RemoteEntry(path: 'S', isFolder: true)],
    'S': [
      const RemoteEntry(path: 'S/Album', isFolder: true),
      RemoteEntry(
        path: 'S/a.txt',
        isFolder: false,
        size: 3,
        modified: DateTime.fromMillisecondsSinceEpoch(1000),
      ),
      const RemoteEntry(path: 'S/b.txt', isFolder: false, size: 4),
    ],
    'S/Album': [],
  };
  var trashed = <TrashedItem>[
    TrashedItem(
      id: 'one',
      original: 'S/old.txt',
      trashed: DateTime(2026),
      entry: const RemoteEntry(
        path: 'S/.localfiles-trash/one/item/old.txt',
        isFolder: false,
        size: 2000,
      ),
      fileCount: 1,
    ),
  ];

  /// Names that are taken where something moves or is renamed to.
  final taken = <String>{};
  final calls = <String>[];
  var photos = <RemoteEntry>[];

  /// The connection drops at these.
  var dropSecondMove = false;
  var dropMedia = false;

  @override
  PairedPhone get phone => const PairedPhone(
    fingerprint: 'f',
    name: 'Phone',
    token: 't',
    host: '127.0.0.1',
    port: 1,
  );

  @override
  Future<List<RemoteEntry>> list(String path) async => folders[path]!;

  @override
  Future<List<RemoteEntry>> media(
    MediaFilter filter, {
    int offset = 0,
    int limit = 200,
  }) async {
    if (dropMedia) throw const FriendlyException('Lost.');
    return photos.skip(offset).take(limit).toList();
  }

  @override
  Future<List<ChangeResult>> move(
    List<String> paths,
    String folder, {
    Clash clash = Clash.ask,
  }) async {
    calls.add('move ${paths.join(',')} to $folder, ${clash.name}');
    if (dropSecondMove && clash != Clash.ask) {
      throw const ConnectionLostException('Lost.');
    }
    return [
      for (final path in paths)
        ChangeResult(
          path,
          newPath: '$folder/${path.split('/').last}',
          clash: clash == Clash.ask && taken.contains(path.split('/').last),
        ),
    ];
  }

  @override
  Future<ChangeResult> rename(String path, String name) async {
    calls.add('rename $path to $name');
    return ChangeResult(path, clash: taken.contains(name));
  }

  @override
  Future<List<ChangeResult>> trash(
    List<String> paths, {
    Map<String, String> versions = const {},
  }) async {
    calls.add('trash ${paths.join(',')} $versions');
    folders['S']!.removeWhere((entry) => paths.contains(entry.path));
    return [for (final path in paths) ChangeResult(path)];
  }

  @override
  Future<String> createFolder(String parent, String name) async {
    calls.add('folder $parent/$name');
    return '$parent/$name';
  }

  @override
  Future<List<TrashedItem>> listTrash() async => trashed;

  @override
  Future<List<ChangeResult>> restore(List<String> ids) async {
    calls.add('restore ${ids.join(',')}');
    return [for (final id in ids) ChangeResult(id, newPath: 'S/old (1).txt')];
  }

  @override
  Future<List<ChangeResult>> deleteForever(List<String> ids) async {
    calls.add('delete forever ${ids.join(',')}');
    trashed = [];
    return [for (final id in ids) ChangeResult(id)];
  }

  @override
  Future<FileDetails> details(String path) async =>
      const FileDetails(width: 4000, height: 3000, camera: 'iQOO 12');

  @override
  Future<Uint8List> thumbnail(String path, int size) async =>
      throw const FriendlyException('No preview.');

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Phone phone;

  Future<void> open(WidgetTester tester, String tab) async {
    phone = _Phone();
    final state = PcState(JsonStore('unused', 'unused.json'))..client = phone;
    await tester.pumpWidget(MaterialApp(home: BrowserPage(state: state)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(tab));
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }

  Future<void> select(WidgetTester tester, List<String> names) async {
    for (final name in names) {
      await tester.tap(find.bySemanticsLabel('Select $name'));
      await tester.pumpAndSettle();
    }
  }

  Future<void> openStorage(WidgetTester tester) async {
    await open(tester, 'Files');
    await press(tester, 'S');
  }

  testWidgets('deleting asks first, and keeps files that changed', (
    tester,
  ) async {
    await openStorage(tester);
    await select(tester, ['a.txt']);
    await press(tester, 'Delete');
    await press(tester, 'Cancel');
    expect(phone.calls, isEmpty);

    await press(tester, 'Delete');
    await press(tester, 'Move to trash');
    expect(phone.calls, ['trash S/a.txt {S/a.txt: 3-1000}']);
    expect(find.text('Moved to trash: 1 item'), findsOneWidget);
    // The list reloaded.
    expect(find.text('a.txt'), findsNothing);
  });

  testWidgets('a move asks about each taken name', (tester) async {
    await openStorage(tester);
    phone.taken.addAll(['a.txt', 'b.txt']);
    await select(tester, ['a.txt', 'b.txt']);
    await press(tester, 'Move');
    await press(tester, 'S');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Replace it');
    await press(tester, 'Skip');
    expect(phone.calls, [
      'move S/a.txt,S/b.txt to S/Album, ask',
      'move S/a.txt to S/Album, replace',
    ]);
    expect(find.text('Moved 1 item, 1 skipped'), findsOneWidget);
  });

  testWidgets('one answer can cover all taken names', (tester) async {
    await openStorage(tester);
    phone.taken.addAll(['a.txt', 'b.txt']);
    await select(tester, ['a.txt', 'b.txt']);
    await press(tester, 'Move');
    await press(tester, 'S');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Do the same for the rest');
    await press(tester, 'Keep both');
    expect(phone.calls.last, 'move S/a.txt,S/b.txt to S/Album, keepBoth');
  });

  testWidgets('a move that breaks off reports what was done', (tester) async {
    await openStorage(tester);
    phone
      ..taken.add('b.txt')
      ..dropSecondMove = true;
    await select(tester, ['a.txt', 'b.txt']);
    await press(tester, 'Move');
    await press(tester, 'S');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Keep both');
    expect(
      find.textContaining('Moved 1 item. The connection was lost.'),
      findsOneWidget,
    );
  });

  testWidgets('photos stay when reloading them fails', (tester) async {
    await open(tester, 'Files');
    phone.photos = [
      RemoteEntry(
        path: 'S/a.jpg',
        isFolder: false,
        taken: DateTime(2026, 3, 1),
      ),
    ];
    await press(tester, 'Photos');
    await press(tester, 'Oldest first');
    expect(find.text('1 March 2026'), findsOneWidget);

    phone.dropMedia = true;
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    await press(tester, 'Delete');
    await press(tester, 'Move to trash');
    expect(find.text('1 March 2026'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);

    phone
      ..dropMedia = false
      ..photos = [];
    await press(tester, 'Try again');
    expect(find.text('1 March 2026'), findsNothing);
  });

  testWidgets('photos after a page of files that are gone still show', (
    tester,
  ) async {
    await open(tester, 'Files');
    phone.photos = [
      for (var i = 0; i < 200; i++)
        const RemoteEntry(path: '', isFolder: false),
      RemoteEntry(
        path: 'S/a.jpg',
        isFolder: false,
        taken: DateTime(2026, 3, 1),
      ),
    ];
    await press(tester, 'Photos');
    await press(tester, 'Oldest first');
    expect(find.text('1 March 2026'), findsOneWidget);
  });

  testWidgets('files outside the shared storage are explained', (tester) async {
    await open(tester, 'Files');
    phone.photos = [const RemoteEntry(path: '', isFolder: false, size: 5)];
    await press(tester, 'Photos');
    await press(tester, 'Oldest first');
    expect(find.textContaining('cannot reach'), findsOneWidget);
  });

  testWidgets('a taken name asks for another one', (tester) async {
    await openStorage(tester);
    phone.taken.add('b.txt');
    await select(tester, ['a.txt']);
    await press(tester, 'Rename');
    await tester.enterText(find.byType(TextField), 'b.txt');
    await press(tester, 'Rename');
    expect(
      find.text('Something with that name is already there.'),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), 'c.txt');
    await press(tester, 'Rename');
    expect(phone.calls, ['rename S/a.txt to b.txt', 'rename S/a.txt to c.txt']);
  });

  testWidgets('a new folder is made in the open folder', (tester) async {
    await openStorage(tester);
    await press(tester, 'New folder');
    await tester.enterText(find.byType(TextField), 'Trip');
    await press(tester, 'Create');
    expect(phone.calls, ['folder S/Trip']);
  });

  testWidgets('emptying the trash needs a confirmation', (tester) async {
    await open(tester, 'Trash');
    expect(find.text('Trash: 1 item, 2.0 kB'), findsOneWidget);
    await press(tester, 'Empty trash');
    expect(find.textContaining('This cannot be undone.'), findsOneWidget);
    await press(tester, 'Cancel');
    expect(phone.calls, isEmpty);

    await press(tester, 'Empty trash');
    await press(tester, 'Delete forever');
    expect(phone.calls, ['delete forever one']);
    expect(find.text('The trash is empty.'), findsOneWidget);
  });

  testWidgets('restoring says when the name was taken', (tester) async {
    await open(tester, 'Trash');
    await select(tester, ['old.txt']);
    await press(tester, 'Restore');
    expect(phone.calls, ['restore one']);
    expect(
      find.text('Restored 1 item, 1 renamed, because the name was taken'),
      findsOneWidget,
    );
  });

  RemoteEntry picture(String name) =>
      RemoteEntry(path: 'S/$name', isFolder: false, size: 5);

  Future<void> openViewer(WidgetTester tester, List<String> names) async {
    await open(tester, 'Trash');
    phone.folders['S'] = [for (final name in names) picture(name)];
    await press(tester, 'Files');
    await press(tester, 'S');
    await press(tester, names.first);
  }

  Future<void> tap(WidgetTester tester, String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await tester.pumpAndSettle();
  }

  testWidgets('deleting in the viewer goes on, then closes', (tester) async {
    await openViewer(tester, ['a.jpg', 'b.jpg']);
    await tap(tester, 'Delete');
    await press(tester, 'Cancel');
    expect(phone.calls, isEmpty);
    expect(find.widgetWithText(AppBar, 'a.jpg'), findsOneWidget);

    expect(find.text('1 of 2, 5 B'), findsOneWidget);

    await tap(tester, 'Delete');
    await press(tester, 'Move to trash');
    expect(find.widgetWithText(AppBar, 'b.jpg'), findsOneWidget);
    expect(find.text('1 of 1, 5 B'), findsOneWidget);
    // The key asks as well.
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    await press(tester, 'Move to trash');
    expect(find.byTooltip('Next'), findsNothing);
    expect(find.text('This folder is empty.'), findsOneWidget);
  });

  testWidgets('a move in the viewer asks about a taken name', (tester) async {
    await openViewer(tester, ['a.jpg', 'b.jpg']);
    phone.taken.add('a.jpg');
    phone.folders['S/Album'] = [];
    phone.folders['']!.add(const RemoteEntry(path: 'S/Album', isFolder: true));
    await tap(tester, 'Move');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Skip');
    expect(find.widgetWithText(AppBar, 'a.jpg'), findsOneWidget);

    await tap(tester, 'Move');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Keep both');
    expect(phone.calls.last, 'move S/a.jpg to S/Album, keepBoth');
    expect(find.widgetWithText(AppBar, 'b.jpg'), findsOneWidget);
  });

  testWidgets('renaming in the viewer keeps the file open', (tester) async {
    await openViewer(tester, ['a.jpg']);
    await tap(tester, 'Rename');
    await tester.enterText(find.byType(TextField), 'c.jpg');
    await press(tester, 'Rename');
    expect(phone.calls, ['rename S/a.jpg to c.jpg']);
    expect(find.widgetWithText(AppBar, 'c.jpg'), findsOneWidget);
  });

  testWidgets('files can be shown and selected as thumbnails', (tester) async {
    await openStorage(tester);
    await tap(tester, 'Show thumbnails');
    expect(find.byType(GridView), findsOneWidget);
    await select(tester, ['a.txt']);
    expect(find.textContaining('1 selected'), findsOneWidget);
    await press(tester, 'Album');
    expect(find.text('This folder is empty.'), findsOneWidget);
    await press(tester, 'S');
    await tap(tester, 'Show as list');
    expect(find.byType(GridView), findsNothing);
  });

  testWidgets('a photo zooms, and the next one shows all of it', (
    tester,
  ) async {
    await openViewer(tester, ['a.jpg', 'b.jpg']);
    await tap(tester, 'Zoom in');
    expect(find.text('150%'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.minus, character: '-');
    await tester.pumpAndSettle();
    expect(find.text('100%'), findsOneWidget);

    final middle = tester.getCenter(find.byType(InteractiveViewer));
    await tester.tapAt(middle);
    await tester.pump(kDoubleTapMinTime);
    await tester.tapAt(middle);
    await tester.pumpAndSettle();
    expect(find.text('250%'), findsOneWidget);

    await tap(tester, 'Next');
    expect(find.text('100%'), findsOneWidget);
  });

  testWidgets('a slightly moving double click still zooms', (tester) async {
    await openViewer(tester, ['a.jpg']);
    Future<void> click() async {
      final mouse = await tester.startGesture(
        tester.getCenter(find.byType(InteractiveViewer)),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(4, 3));
      await mouse.up();
      await tester.pump(kDoubleTapMinTime);
    }

    await click();
    await click();
    await tester.pumpAndSettle();
    expect(find.text('250%'), findsOneWidget);

    // A smaller area leaves no empty strip.
    await tap(tester, 'Show details');
    final zoom = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    final size = tester.getSize(find.byType(InteractiveViewer));
    final shift = zoom.value.getTranslation();
    expect(shift.x, inInclusiveRange(size.width * -1.5, 0));
    expect(shift.y, inInclusiveRange(size.height * -1.5, 0));
  });

  testWidgets('details show beside the file and follow it', (tester) async {
    await openViewer(tester, ['a.jpg', 'b.jpg']);
    await tap(tester, 'Show details');
    expect(find.text('4000 × 3000 (12.0 MP)'), findsOneWidget);
    expect(find.text('iQOO 12'), findsOneWidget);
    await tap(tester, 'Next');
    expect(find.widgetWithText(SelectionArea, 'b.jpg'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyI, character: 'i');
    await tester.pumpAndSettle();
    expect(find.text('iQOO 12'), findsNothing);
  });

  testWidgets('a folder named like a photo stays out of the viewer', (
    tester,
  ) async {
    await open(tester, 'Trash');
    phone.folders['S'] = [
      const RemoteEntry(path: 'S/Trip.jpg', isFolder: true),
      picture('a.jpg'),
    ];
    await press(tester, 'Files');
    await press(tester, 'S');
    await press(tester, 'a.jpg');
    final previous = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.chevron_left),
    );
    expect(previous.onPressed, isNull);
  });

  testWidgets('what leaves in the viewer is no longer selected', (
    tester,
  ) async {
    await open(tester, 'Trash');
    phone.folders['S'] = [picture('a.jpg'), picture('b.jpg')];
    await press(tester, 'Files');
    await press(tester, 'S');
    await select(tester, ['a.jpg', 'b.jpg']);
    await press(tester, 'a.jpg');
    await tap(tester, 'Delete');
    await press(tester, 'Move to trash');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('1 selected'), findsOneWidget);
  });

  testWidgets('a replaced file leaves the viewer with the moved one', (
    tester,
  ) async {
    await open(tester, 'Files');
    phone
      ..photos = [
        for (final path in ['S/a.jpg', 'S/Album/a.jpg', 'S/b.jpg'])
          RemoteEntry(path: path, isFolder: false, taken: DateTime(2026, 3, 1)),
      ]
      ..folders['S/Album'] = []
      ..folders['']!.add(const RemoteEntry(path: 'S/Album', isFolder: true))
      ..taken.add('a.jpg');
    await press(tester, 'Photos');
    await press(tester, 'Oldest first');
    await tester.tap(find.bySemanticsLabel('a.jpg').first);
    await tester.pumpAndSettle();
    await tap(tester, 'Move');
    await press(tester, 'Album');
    await press(tester, 'Move here');
    await press(tester, 'Replace it');
    expect(find.widgetWithText(AppBar, 'b.jpg'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.chevron_left),
          )
          .onPressed,
      isNull,
    );
  });
}
