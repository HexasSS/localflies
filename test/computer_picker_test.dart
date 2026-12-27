@TestOn('windows')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/pc/computer_picker.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// The box for the file name in the dialog.
const _fileName = 0x47c;

/// BM_CLICK, which win32 does not have.
const _click = 0x00F5;

/// The dialog of this process, once it shows.
Future<int> _dialog() async {
  for (var i = 0; i < 300; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final found = using((arena) {
      final type = '#32770'.toNativeUtf16(allocator: arena);
      final id = arena<Uint32>();
      var window = 0;
      while ((window = FindWindowEx(0, window, type, nullptr)) != 0) {
        GetWindowThreadProcessId(window, id);
        if (id.value == pid && IsWindowVisible(window) != 0) return window;
      }
      return 0;
    });
    if (found != 0) {
      // It shows a moment before it takes answers.
      await Future<void>.delayed(const Duration(seconds: 1));
      return found;
    }
  }
  throw StateError('No dialog');
}

Future<void> _press(int button, {String? name}) async {
  final dialog = await _dialog();
  if (name != null) {
    using((arena) {
      SendMessage(
        GetDlgItem(dialog, _fileName),
        WM_SETTEXT,
        0,
        name.toNativeUtf16(allocator: arena).address,
      );
    });
  }
  PostMessage(GetDlgItem(dialog, button), _click, 0, 0);
}

void main() {
  late Directory folder;

  setUp(() async {
    final temp = await Directory.systemTemp.createTemp('picker');
    folder = Directory(await temp.resolveSymbolicLinks());
  });
  tearDown(() => folder.delete(recursive: true));

  test('starts in the folder that was chosen before', () async {
    final picked = pickComputerFolder(confirm: 'Here', initial: folder.path);
    await _press(IDOK);
    expect(p.equals((await picked)!, folder.path), isTrue);
  });

  test('starts elsewhere when that folder is gone', () async {
    final picked = pickComputerFolder(
      confirm: 'Here',
      initial: p.join(folder.path, 'gone'),
    );
    await _press(IDCANCEL);
    expect(await picked, isNull);
  });

  test('gives every file that was picked', () async {
    final paths = [
      for (final name in ['one.txt', 'two.txt']) p.join(folder.path, name),
    ];
    for (final path in paths) {
      await File(path).writeAsString('x');
    }
    final picked = pickComputerFiles(confirm: 'Add');
    await _press(IDOK, name: paths.map((path) => '"$path"').join(' '));
    expect(
      (await picked).map(p.basename),
      unorderedEquals(['one.txt', 'two.txt']),
    );
  });

  test('gives no files when the person cancels', () async {
    final picked = pickComputerFiles(confirm: 'Add');
    await _press(IDCANCEL);
    expect(await picked, isEmpty);
  });
}
