import 'dart:async';

import 'package:collection/collection.dart';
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
  BackupState(this.pc, this._store);

  /// How often to look for new photos.
  static const interval = Duration(minutes: 2);

  /// How often to look at all photos, to find old ones that were added.
  static const fullInterval = Duration(hours: 6);

  /// When to try again after some files failed or the backup was blocked.
  static const retryInterval = Duration(minutes: 30);

  final PcState pc;
  final JsonStore _store;
  Timer? _timer;
  PhotoBackup? _running;
  Future<void>? _round;
  DateTime _nextFull = DateTime(0);
  DateTime _notBefore = DateTime(0);
  bool _isWaiting = false;
  bool _isDisposed = false;
  final _sinceSave = Stopwatch()..start();
  final _sinceProgress = Stopwatch()..start();

  bool isOn = false;
  String? _phoneId;

  /// Where the photos go. Null until the backup is set up.
  String? folder;

  /// The phone folders to back up. Null backs up all, also ones that are new
  /// later.
  List<BackupAlbum>? albums;

  /// When the backup of only new photos was set up. Null when it takes all.
  DateTime? since;
  DateTime? lastFinished;
  String? problem;

  /// What could not be copied in the last round.
  Map<String, BackupFailure> failed = const {};
  var _history = BackupHistory();

  /// Chosen phone folders in which the last full look found nothing. They may
  /// be empty, or have another name or place now.
  List<BackupAlbum> missing = const [];

  /// What was on the phone when a backup of only new photos was set up. Dates
  /// cannot tell, because clocks differ and photos arrive with old dates.
  var _ignored = BackupHistory();

  /// The round that is copying now.
  PhotoBackup? get running => _running;

  /// How many files are in the backup.
  int get count => _history.versions.length;

  /// The paths of those [files] that are safe on this computer: this version
  /// was backed up from this path on this phone, and the copy is still there.
  /// The history alone is not enough, because it also keeps what was removed
  /// from the backup folder.
  Future<Set<String>> findCopies(List<RemoteEntry> files) async {
    final folder = this.folder;
    final phone = _pc.client?.phone.fingerprint;
    if (folder == null || phone == null || phone != _phoneId) return const {};
    final known = files.where(_history.contains).toList();
    final found = <String>{};
    // Some at a time, because the folder may be on a slow network drive.
    for (final some in known.slices(50)) {
      await Future.wait([
        for (final file in some)
          PhotoBackup.hasCopy(file, folder).then((isThere) {
            if (isThere) found.add(file.path);
          }),
      ]);
    }
    return found;
  }

  BackupStatus get status {
    if (!isOn) return BackupStatus.off;
    if (_phoneId == null || _phoneId != pc.client?.phone.fingerprint) {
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
    albums = switch (saved['albums']) {
      final List chosen => [
        for (final album in chosen)
          BackupAlbum.fromJson(album as Map<String, dynamic>),
      ],
      _ => null,
    };
    since = _date(saved['since']);
    lastFinished = _date(saved['finished']);
    _history = BackupHistory((saved['files'] as Map).cast<String, String>());
    _ignored = BackupHistory((saved['ignored'] as Map).cast<String, String>());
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
      'albums': albums,
      'since': since?.millisecondsSinceEpoch,
      'finished': lastFinished?.millisecondsSinceEpoch,
      'files': _history.versions,
      'ignored': _ignored.versions,
    });
  }

  /// Turns the backup on with these choices. Another folder starts an empty
  /// backup there. The old one stays as it is. With [onlyNew] the phone must be
  /// reachable, and nothing changes when it is not.
  Future<void> setUp(
    String folder, {
    required bool onlyNew,
    List<BackupAlbum>? albums,
  }) async {
    final ignored = onlyNew
        ? await photosOnPhone(
            (offset, limit) => pc.ask(
              (client) => client.media(
                const MediaFilter(),
                offset: offset,
                limit: limit,
              ),
            ),
          )
        : BackupHistory();
    final old = this.folder;
    await _change(() {
      _ignored = ignored;
      if (folder != old) {
        _history = BackupHistory();
        lastFinished = null;
      }
      this.folder = folder;
      this.albums = albums;
      since = onlyNew ? DateTime.now() : null;
      _turnOn();
    });
    if (old != null && old != folder) await PhotoBackup.removeUnfinished(old);
  }

  /// Backs up other phone folders from now on, or all with null. What is in the
  /// backup already stays there.
  Future<void> chooseAlbums(List<BackupAlbum>? albums) =>
      _change(() => this.albums = albums);

  /// Continues with the choices made before, for the phone that is paired now.
  Future<void> turnOn() => _change(_turnOn);

  void _turnOn() {
    isOn = true;
    _phoneId = pc.client?.phone.fingerprint;
  }

  /// Changes settings between two rounds. If they cannot be saved, the backup
  /// goes on with the old ones.
  Future<void> _change(void Function() apply) async {
    await _stop();
    final before = (
      isOn: isOn,
      phoneId: _phoneId,
      folder: folder,
      albums: albums,
      since: since,
      lastFinished: lastFinished,
      history: _history,
      ignored: _ignored,
    );
    apply();
    try {
      await _save();
    } catch (_) {
      isOn = before.isOn;
      _phoneId = before.phoneId;
      folder = before.folder;
      albums = before.albums;
      since = before.since;
      lastFinished = before.lastFinished;
      _history = before.history;
      _ignored = before.ignored;
      rethrow;
    } finally {
      _nextFull = DateTime(0);
      failed = const {};
      missing = const [];
      _schedule();
      notifyListeners();
    }
  }

  /// The phone's albums. When a cover was just deleted, another photo takes its
  /// place. A cover without a path is left for albums that are not shared.
  Future<List<Album>> phoneAlbums() async {
    final albums = await pc.ask((client) => client.albums(MediaKind.all));
    return Future.wait([
      for (final album in albums)
        if (album.cover.path.isNotEmpty)
          Future.value(album)
        else
          _withOtherCover(album),
    ]);
  }

  Future<Album> _withOtherCover(Album album) async {
    final files = await pc.ask(
      (client) => client.media(MediaFilter(album: album.id)),
    );
    for (final file in files) {
      if (file.path.isEmpty) continue;
      return Album(
        id: album.id,
        name: album.name,
        count: album.count,
        cover: file,
      );
    }
    return album;
  }

  Future<void> turnOff() async {
    isOn = false;
    problem = null;
    failed = const {};
    final stopped = _stop();
    // First, because the app may be closed before the round has ended.
    await _save();
    await stopped;
    if (folder case final folder? when !isOn) {
      await PhotoBackup.removeUnfinished(folder);
    }
  }

  /// Waits for the person's yes, also when the same phone is paired again.
  Future<void> forgetPhone() async {
    _running?.cancel();
    _phoneId = null;
    notifyListeners();
    if (folder != null) await _save();
  }

  Future<void> _stop() async {
    _timer?.cancel();
    _running?.cancel();
    notifyListeners();
    await _round;
  }

  void _schedule() {
    _timer?.cancel();
    if (!isOn) return;
    _timer = Timer.periodic(interval, (_) {
      if (DateTime.now().isAfter(_notBefore)) unawaited(look());
    });
    unawaited(look());
  }

  /// Looks at all photos now, also those that failed before.
  Future<void> runNow() async {
    // A round that is only saving its result would not look again.
    if (_running == null) await _round;
    _nextFull = DateTime(0);
    failed = const {};
    await look();
  }

  /// Looks for new photos, unless that is already going on.
  Future<void> look() => _round ??= _run().whenComplete(() => _round = null);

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
      client: () => pc.client?.phone.fingerprint == phoneId ? pc.client : null,
      reconnect: pc.relocate,
      folder: folder,
      history: _history,
      albums: albums?.map((album) => album.id).toSet(),
      ignored: _ignored,
      earlierFailures: failed,
      // What the person copies by hand goes first.
      isPaused: () => pc.copier != null,
      onProgress: _onProgress,
    );
    _notBefore = DateTime(0);
    final full = !started.isBefore(_nextFull);
    try {
      await backup.run(full: full);
      _isWaiting = false;
      problem = null;
      lastFinished = DateTime.now();
      if (full) {
        failed = const {};
        _nextFull = started.add(fullInterval);
      }
      final retry = started.add(retryInterval);
      if ((failed.isNotEmpty || backup.failed.isNotEmpty) &&
          retry.isBefore(_nextFull)) {
        _nextFull = retry;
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
      if (backup.missing case final ids?) {
        missing = [
          for (final album in albums ?? const <BackupAlbum>[])
            if (ids.contains(album.id)) album,
        ];
      }
      if (isOn) {
        failed = {
          for (final MapEntry(key: path, :value) in failed.entries)
            if (!backup.done.contains(path)) path: value,
          ...backup.failed,
        };
      }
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

  /// A round can still be saving when the window closes.
  @override
  void notifyListeners() {
    if (!_isDisposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _timer?.cancel();
    _running?.cancel();
    super.dispose();
  }
}
