import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/photo_backup.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/backup_state.dart';
import 'package:localfiles/pc/backup_view.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:material_ui/material_ui.dart';

class _Backup extends BackupState {
  _Backup() : super(PcState(_store), _store);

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
}
