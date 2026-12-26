import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/store.dart';

/// Whether the app starts with Windows and stays near the clock. Both are off
/// until the person turns them on. The work itself is in the Windows runner.
class WindowsSettings extends ChangeNotifier {
  WindowsSettings(this._store);

  static const channel = MethodChannel('localfiles/windows');

  final JsonStore _store;
  bool startWithWindows = false;
  bool keepInTray = false;

  /// The person turned the start off in Windows itself.
  bool isBlocked = false;

  /// Counts how often closing the window hid it.
  final hidden = ValueNotifier(0);

  Future<void> load() async {
    channel.setMethodCallHandler((call) async {
      if (call.method == 'hidden') hidden.value++;
    });
    final saved = await _store.read();
    startWithWindows = saved['start'] == true;
    keepInTray = saved['tray'] == true;
    try {
      // Also points the start at this copy of the app, which may be a new one.
      await _apply();
    } on PlatformException {
      // The app must still open. The next change reports problems.
    }
  }

  Future<void> setStartWithWindows(bool on) =>
      _change(start: on, tray: keepInTray, turnedOn: on);

  Future<void> setKeepInTray(bool on) =>
      _change(start: startWithWindows, tray: on);

  Future<void> _change({
    required bool start,
    required bool tray,
    bool turnedOn = false,
  }) async {
    final before = (startWithWindows, keepInTray);
    startWithWindows = start;
    keepInTray = tray;
    try {
      await _apply(turnedOn: turnedOn);
    } on PlatformException {
      startWithWindows = before.$1;
      keepInTray = before.$2;
      rethrow;
    }
    notifyListeners();
    await _store.write({'start': start, 'tray': tray});
  }

  Future<void> _apply({bool turnedOn = false}) async {
    isBlocked =
        await channel.invokeMethod<bool>('apply', {
          'startWithWindows': startWithWindows,
          'keepInTray': keepInTray,
          'turnedOn': turnedOn,
        }) ??
        false;
  }
}
