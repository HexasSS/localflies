import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/connection_retry.dart';
import '../core/models.dart';
import '../core/photo_backup.dart';
import '../core/store.dart';
import 'pc_state.dart';

enum BackupStatus {
  off,

  /// Another phone, or the same one after installing its app again, was paired
  /// since the backup was turned on.
  otherPhone,
  waitingForPhone,
  running,
  upToDate,

  /// See [BackupState.problem].
  blocked,
}

/// The automatic photo backup: its settings, and when it runs.
class BackupState extends ChangeNotifier {
  BackupState(this._pc, this._store);

  /// How often to look for new photos.
  static const interval = Duration(minutes: 2);

  /// How often to look at all photos, to find old ones that were added.
  static const fullInterval = Duration(hours: 6);

  /// When to try again after some files failed or the backup was blocked.
  static const retryInterval = Duration(minutes: 30);

  final PcState _pc;
  final JsonStore _store;
  Timer? _timer;
  PhotoBackup? _running;
  Future<void>? _round;
  DateTime _nextFull = DateTime(0);
  DateTime _notBefore = DateTime(0);
  bool _isWaiting = false;
  final _sinceSave = Stopwatch()..start();
  final _sinceProgress = Stopwatch()..start();

  bool isOn = false;
  String? _phoneId;

  /// Where the photos go. Null until the backup is set up.
  String? folder;

  /// Set when only photos from this moment on are backed up.
  DateTime? since;
  DateTime? lastFinished;
  String? problem;

  /// What could not be copied in the last round.
  List<String> failed = const [];
  var _history = BackupHistory();

  /// The round that is copying now.
  PhotoBackup? get running => _running;

  /// How many files are in the backup.
  int get count => _history.versions.length;

  BackupStatus get status {
    if (!isOn) return BackupStatus.off;
    if (_phoneId != _pc.client?.phone.fingerprint) {
      return BackupStatus.otherPhone;
    }
    if (_running?.isConnected ?? false) return BackupStatus.running;
    if (problem != null) return BackupStatus.blocked;
    if (_isWaiting || lastFinished == null) return BackupStatus.waitingForPhone;
    return BackupStatus.upToDate;
  }

  Future<void> load() async {
    final saved = await _store.read();
    if (saved.isEmpty) return;
    isOn = saved['on'] as bool;
    _phoneId = saved['phone'] as String?;
    folder = saved['folder'] as String?;
    since = _date(saved['since']);
    lastFinished = _date(saved['finished']);
    _history = BackupHistory((saved['files'] as Map).cast<String, String>());
    _schedule();
  }

  static DateTime? _date(Object? value) =>
      value is int ? DateTime.fromMillisecondsSinceEpoch(value) : null;

  Future<void> _save() {
    _sinceSave.reset();
    return _store.write({
      'on': isOn,
      'phone': _phoneId,
      'folder': folder,
      'since': since?.millisecondsSinceEpoch,
      'finished': lastFinished?.millisecondsSinceEpoch,
      'files': _history.versions,
    });
  }

  /// Turns the backup on with these choices. Another folder starts an empty
  /// backup there. The old one stays as it is.
  Future<void> setUp(String folder, {required bool onlyNew}) async {
    await _stop();
    if (folder != this.folder) {
      _history = BackupHistory();
      lastFinished = null;
    }
    this.folder = folder;
    since = onlyNew ? DateTime.now() : null;
    await turnOn();
  }

  /// Continues with the choices made before, for the phone that is paired now.
  Future<void> turnOn() async {
    await _stop();
    isOn = true;
    _phoneId = _pc.client?.phone.fingerprint;
    _nextFull = DateTime(0);
    await _save();
    _schedule();
  }

  Future<void> turnOff() async {
    isOn = false;
    problem = null;
    failed = const [];
    await _stop();
    await _save();
  }

  /// Stops the current round. A later one continues.
  void cancel() => _running?.cancel();

  Future<void> _stop() async {
    _timer?.cancel();
    cancel();
    notifyListeners();
    await _round;
  }

  void _schedule() {
    _timer?.cancel();
    if (!isOn) return;
    _timer = Timer.periodic(interval, (_) {
      if (DateTime.now().isAfter(_notBefore)) unawaited(_start());
    });
    unawaited(_start());
  }

  /// Looks at all photos now.
  Future<void> runNow() async {
    // A round that is only saving its result would not look again.
    if (_running == null) await _round;
    _nextFull = DateTime(0);
    await _start();
  }

  Future<void> _start() => _round ??= _run().whenComplete(() => _round = null);

  Future<void> _run() async {
    final folder = this.folder;
    final phoneId = _phoneId;
    if (!isOn ||
        folder == null ||
        phoneId == null ||
        status == BackupStatus.otherPhone) {
      return;
    }
    final started = DateTime.now();
    final backup = _running = PhotoBackup(
      phoneId: phoneId,
      // Never another phone, even when one is paired halfway.
      client: () =>
          _pc.client?.phone.fingerprint == phoneId ? _pc.client : null,
      reconnect: _pc.relocate,
      folder: folder,
      history: _history,
      since: since,
      // What the person copies by hand goes first.
      isPaused: () => _pc.copier != null,
      onProgress: _onProgress,
    );
    _notBefore = DateTime(0);
    final full = !started.isBefore(_nextFull);
    try {
      await backup.run(full: full);
      _isWaiting = false;
      problem = null;
      // A quick look does not try the older ones again.
      if (full || backup.failed.isNotEmpty) failed = backup.failed;
      lastFinished = DateTime.now();
      if (full) {
        _nextFull = started.add(failed.isEmpty ? fullInterval : retryInterval);
      }
    } on CopyCancelled {
      _nextFull = DateTime(0);
    } on ConnectionLostException {
      _nextFull = DateTime(0);
      _isWaiting = true;
      problem = null;
    } catch (error) {
      _nextFull = DateTime(0);
      _notBefore = started.add(retryInterval);
      problem = explain(error);
    } finally {
      _running = null;
    }
    try {
      await _save();
    } on Exception catch (error) {
      problem = explain(error);
    }
    notifyListeners();
  }

  void _onProgress() {
    if (_sinceSave.elapsed > const Duration(seconds: 10)) {
      // The last save of the round reports problems.
      _save().ignore();
    }
    if (_sinceProgress.elapsedMilliseconds < 100) return;
    _sinceProgress.reset();
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    cancel();
    super.dispose();
  }
}
