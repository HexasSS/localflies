import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/models.dart';
import 'package:localfiles/core/pc_client.dart';
import 'package:localfiles/core/photo_backup.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/backup_state.dart';
import 'package:localfiles/pc/backup_view.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:material_ui/material_ui.dart';

class _Phone implements PcClient {
  @override
  Future<List<Album>> albums(MediaKind kind) async => [
    for (final path in ['S/DCIM/Camera', 'S/Pictures/Trip'])
      Album(
        id: path,
        name: path.split('/').last,
        count: 2,
        cover: RemoteEntry(path: '$path/a.jpg', isFolder: false),
      ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw const FriendlyException('No.');
}

class _Backup extends BackupState {
  _Backup() : super(PcState(_store)..client = _Phone(), _store);

  @override
  Future<void> chooseAlbums(List<BackupAlbum>? albums) async {
    this.albums = albums;
    notifyListeners();
  }

  static final _store = JsonStore('unused', 'unused.json');
  BackupStatus now = BackupStatus.off;
  int started = 0;

  @override
  BackupStatus get status => now;

  @override
  Future<void> runNow() async => started++;

  @override
  Future<void> turnOn() async {
    isOn = true;
    now = BackupStatus.upToDate;
    lastFinished = DateTime(2026);
    notifyListeners();
  }
}

void main() {
  late _Backup backup;

  Future<void> open(WidgetTester tester, BackupStatus status) async {
    backup = _Backup()
      ..now = status
      ..isOn = status != BackupStatus.off
      ..folder = r'D:\Photos'
      ..lastFinished = DateTime(2026);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: BackupView(backup: backup)),
      ),
    );
  }

  testWidgets('says when it runs, and turns on with one switch', (
    tester,
  ) async {
    await open(tester, BackupStatus.off);
    expect(find.textContaining('This app must be running'), findsOneWidget);
    expect(find.textContaining('Sharing must be on'), findsOneWidget);
    expect(find.text('Back up now'), findsNothing);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(find.textContaining('Up to date'), findsOneWidget);
    await tester.tap(find.text('Back up now'));
    expect(backup.started, 1);
  });

  testWidgets('says why it waits', (tester) async {
    await open(tester, BackupStatus.waitingForPhone);
    expect(find.textContaining('Waiting for your phone'), findsOneWidget);
  });

  testWidgets('asks before it continues with a phone paired again', (
    tester,
  ) async {
    await open(tester, BackupStatus.otherPhone);
    expect(find.text('Back up now'), findsNothing);
    await tester.tap(find.text('Continue the backup'));
    await tester.pump();
    expect(find.textContaining('Up to date'), findsOneWidget);
  });

  testWidgets('shows what failed', (tester) async {
    await open(tester, BackupStatus.upToDate);
    backup
      ..failed = {'S/a.jpg': const BackupFailure('1-1', 'a.jpg: No.')}
      ..notifyListeners();
    await tester.pump();
    expect(find.textContaining('1 file could not be copied'), findsOneWidget);
    await tester.tap(find.text('Show which'));
    await tester.pumpAndSettle();
    expect(find.text('a.jpg: No.'), findsOneWidget);
  });

  testWidgets('the phone folders can be chosen', (tester) async {
    await open(tester, BackupStatus.upToDate);
    expect(find.text('All folders with photos or videos'), findsOneWidget);
    await tester.tap(find.text('Choose folders'));
    await tester.pumpAndSettle();
    // One by one only after "All folders" is off.
    await tester.tap(find.text('Trip'));
    await tester.tap(find.text('All folders'));
    await tester.pump();
    await tester.tap(find.text('Use these folders'));
    await tester.pumpAndSettle();
    expect(find.text('Which folders on the phone?'), findsOneWidget);
    await tester.tap(find.text('Trip'));
    await tester.pump();
    await tester.tap(find.text('Use these folders'));
    await tester.pumpAndSettle();
    expect(backup.albums!.single.path, 'S/Pictures/Trip');
    expect(find.text('Trip'), findsOneWidget);
  });

  testWidgets('says when a chosen folder has nothing', (tester) async {
    await open(tester, BackupStatus.upToDate);
    backup
      ..missing = const [BackupAlbum(id: 'x', path: 'S/Trip')]
      ..notifyListeners();
    await tester.pump();
    expect(find.text('Nothing found in Trip'), findsOneWidget);
    expect(find.textContaining('Up to date'), findsNothing);
  });

  testWidgets('a chosen folder that is gone still shows', (tester) async {
    await open(tester, BackupStatus.upToDate);
    await backup.chooseAlbums(const [BackupAlbum(id: 'x', path: 'S/Gone')]);
    await tester.pump();
    await tester.tap(find.text('Choose folders'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Not on the phone now'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(backup.albums!.single.path, 'S/Gone');
  });
}
