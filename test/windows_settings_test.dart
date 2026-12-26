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
  late int shows;
  late Directory folder;

  setUp(() async {
    sent = [];
    refuses = false;
    shows = 0;
    folder = await Directory.systemTemp.createTemp('windows_settings');
    messenger.setMockMethodCallHandler(WindowsSettings.channel, (call) async {
      if (refuses) throw PlatformException(code: 'refused');
      if (call.method == 'show') {
        shows++;
        return null;
      }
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

  test('a settings file that cannot be read changes nothing', () async {
    // Bytes that are not text make reading fail.
    await File('${folder.path}/windows.json').writeAsBytes([0xff, 0xfe, 0]);
    await settings().load();
    expect(sent, isEmpty);
  });

  test('a choice that cannot be saved is taken back', () async {
    final it = settings();
    await it.load();
    // A folder in its place makes the write fail.
    await Directory('${folder.path}/windows.json.tmp').create();
    await expectLater(
      it.setKeepInTray(true),
      throwsA(isA<FileSystemException>()),
    );
    expect(it.keepInTray, false);
    expect(sent.last['keepInTray'], false);
  });

  test('knows whether the window is hidden', () async {
    final it = settings();
    await it.load();
    Future<void> say(String method) => messenger.handlePlatformMessage(
      WindowsSettings.channel.name,
      WindowsSettings.channel.codec.encodeMethodCall(MethodCall(method)),
      (_) {},
    );
    await say('hidden');
    expect(it.hidden.value, true);
    await say('shown');
    expect(it.hidden.value, false);
    await it.show();
    expect(shows, 1);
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
