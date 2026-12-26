import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/store.dart';
import 'package:localfiles/pc/backup_state.dart';
import 'package:localfiles/pc/backup_view.dart';
import 'package:localfiles/pc/pc_state.dart';
import 'package:localfiles/pc/windows_settings.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<Map<Object?, Object?>> sent;
  late bool refuses;
  late Directory folder;

  setUp(() async {
    sent = [];
    refuses = false;
    folder = await Directory.systemTemp.createTemp('windows_settings');
    messenger.setMockMethodCallHandler(WindowsSettings.channel, (call) async {
      if (refuses) throw PlatformException(code: 'refused');
      sent.add(call.arguments as Map<Object?, Object?>);
      return false;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(WindowsSettings.channel, null);
    await folder.delete(recursive: true);
  });

  WindowsSettings settings() =>
      WindowsSettings(JsonStore(folder.path, 'windows.json'));

  test('both are off at first, and choices are kept', () async {
    final first = settings();
    await first.load();
    expect(sent.single, {
      'startWithWindows': false,
      'keepInTray': false,
      'turnedOn': false,
    });
    await first.setStartWithWindows(true);
    expect(sent.last['turnedOn'], true);
    await first.setKeepInTray(true);
    expect(sent.last['turnedOn'], false);

    // The next start writes the entry again, for the folder it runs from.
    final next = settings();
    await next.load();
    expect(sent.last, {
      'startWithWindows': true,
      'keepInTray': true,
      'turnedOn': false,
    });
  });

  test('a setting Windows refuses stays as it was', () async {
    final it = settings();
    await it.load();
    refuses = true;
    await expectLater(
      it.setStartWithWindows(true),
      throwsA(isA<PlatformException>()),
    );
    expect(it.startWithWindows, false);
  });

  testWidgets('the backup page has both switches', (tester) async {
    // Made outside, because file access does not run in a widget test.
    final windows = _InMemory();
    final store = JsonStore('unused', 'unused.json');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackupView(
            backup: BackupState(PcState(store), store),
            windows: windows,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Start with Windows'));
    await tester.tap(find.text('Keep running near the clock'));
    await tester.pump();
    expect(windows.startWithWindows, true);
    expect(windows.keepInTray, true);
  });
}

class _InMemory extends WindowsSettings {
  _InMemory() : super(JsonStore('unused', 'unused.json'));

  @override
  Future<void> setStartWithWindows(bool on) async {
    startWithWindows = on;
    notifyListeners();
  }

  @override
  Future<void> setKeepInTray(bool on) async {
    keepInTray = on;
    notifyListeners();
  }
}
