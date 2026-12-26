import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../core/photo_backup.dart';
import 'actions.dart';
import 'album_picker.dart';
import 'backup_state.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'pc_state.dart';
import 'windows_settings.dart';

/// Turns the automatic photo backup on and off, and says how it is going.
class BackupView extends StatelessWidget {
  const BackupView({super.key, required this.backup, this.windows});

  final BackupState backup;
  final WindowsSettings? windows;

  /// Asks for the folder and for which photos. Nothing changes until all is
  /// answered.
  Future<void> _setUp(BuildContext context) async {
    final folder = await getDirectoryPath(
      initialDirectory: backup.folder,
      confirmButtonText: 'Back up here',
    );
    if (folder == null || !context.mounted) return;
    final choice = await showDialog<_Choice>(
      context: context,
      builder: (context) => _WhichPhotos(backup: backup, folder: folder),
    );
    if (choice == null || !context.mounted) return;
    await _try(
      context,
      () => withProgress(
        context,
        choice.onlyNew ? 'Noting what is on your phone' : 'Turning on',
        () => backup.setUp(
          folder,
          onlyNew: choice.onlyNew,
          albums: choice.albums,
        ),
      ),
    );
  }

  Future<void> _chooseAlbums(BuildContext context) async {
    final choice = await pickAlbums(context, backup, backup.albums);
    if (choice == null || !context.mounted) return;
    await _try(
      context,
      () => withProgress(
        context,
        'Saving',
        () => backup.chooseAlbums(choice.albums),
      ),
    );
  }

  Future<void> _switch(BuildContext context, bool on) async {
    if (on && backup.folder == null) return _setUp(context);
    await _try(context, on ? backup.turnOn : backup.turnOff);
  }

  Future<void> _try(BuildContext context, Future<void> Function() work) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await work();
    } on Exception catch (error) {
      messenger.showSnackBar(SnackBar(content: Text(explain(error))));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: backup,
    builder: (context, _) {
      final folder = backup.folder;
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            'Photo backup',
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Back up photos and videos'),
                    subtitle: const Text(
                      'Copies new ones from your phone to this computer by '
                      'itself.',
                    ),
                    value: backup.isOn,
                    onChanged: (on) => _switch(context, on),
                  ),
                  if (folder != null)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(folder),
                      subtitle: Text(
                        backup.since == null
                            ? 'Old and new photos and videos'
                            : 'Only from '
                                  '${_dayAndTime(context, backup.since!)} on',
                      ),
                      trailing: Wrap(
                        spacing: 8,
                        children: [
                          TextButton(
                            onPressed: () =>
                                _try(context, () => openFolder(folder)),
                            child: const Text('Open folder'),
                          ),
                          TextButton(
                            onPressed: () => _setUp(context),
                            child: const Text('Change'),
                          ),
                        ],
                      ),
                    ),
                  if (folder != null)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(_albumNames(backup.albums)),
                      subtitle: Text(
                        backup.albums == null
                            ? 'Folders on the phone, also new ones'
                            : 'Folders on the phone. Others, also new ones, '
                                  'are not backed up.',
                      ),
                      trailing: TextButton(
                        onPressed: () => _chooseAlbums(context),
                        child: const Text('Choose folders'),
                      ),
                    ),
                  if (backup.isOn) _Status(backup: backup),
                  if (windows case final windows?)
                    _Background(windows: windows),
                  const SizedBox(height: 24),
                  Text(
                    'When it runs',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  const _Point(
                    'This app must be running on the computer. It can be '
                    'minimized. After you quit it, and while the computer '
                    'sleeps, nothing is copied.',
                  ),
                  const _Point(
                    'Sharing must be on in the phone app, and both devices '
                    'must use the same Wi-Fi.',
                  ),
                  const _Point(
                    'New photos are looked for every two minutes. What was '
                    'missed is copied the next time.',
                  ),
                  const _Point(
                    'It only copies. Nothing on the phone is changed or '
                    'deleted, and deleting a photo there keeps its copy here.',
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// The two choices that let the backup run without anyone opening the app.
class _Background extends StatelessWidget {
  const _Background({required this.windows});

  final WindowsSettings windows;

  Future<void> _try(BuildContext context, Future<void> Function() work) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await work();
    } on Exception {
      messenger.showSnackBar(
        const SnackBar(content: Text('Windows did not save the setting.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: windows,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 24),
        Text(
          'In the background',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Start with Windows'),
          subtitle: Text(
            windows.isBlocked && windows.startWithWindows
                ? 'Windows has this turned off under Startup apps. Switch it '
                      'off and on here to allow it again.'
                : 'Opens by itself when you sign in.',
          ),
          value: windows.startWithWindows,
          onChanged: (on) =>
              _try(context, () => windows.setStartWithWindows(on)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Keep running near the clock'),
          subtitle: const Text(
            'Closing the window only hides it. Click the icon near the clock '
            'to open it, or right-click it to quit.',
          ),
          value: windows.keepInTray,
          onChanged: (on) => _try(context, () => windows.setKeepInTray(on)),
        ),
      ],
    ),
  );
}

String _albumNames(List<BackupAlbum>? albums) =>
    albums == null ? 'All folders with photos or videos' : _names(albums);

String _names(List<BackupAlbum> albums) {
  final names = albums.take(3).map((album) => album.name).join(', ');
  final more = albums.length - 3;
  return more > 0 ? '$names and $more more' : names;
}

String _dayAndTime(BuildContext context, DateTime date) {
  final words = MaterialLocalizations.of(context);
  return '${words.formatMediumDate(date)}, '
      '${words.formatTimeOfDay(TimeOfDay.fromDateTime(date))}';
}

class _Status extends StatelessWidget {
  const _Status({required this.backup});

  final BackupState backup;

  @override
  Widget build(BuildContext context) {
    final running = backup.running;
    final total = running?.filesTotal;
    final (icon, text) = switch (backup.status) {
      BackupStatus.off => (Icons.backup_outlined, ''),
      BackupStatus.otherPhone => (
        Icons.phonelink_setup,
        'The phone was paired again, so the backup is paused. Continue with '
            'the phone that is connected now? Photos that are already in the '
            'folder are not copied again.',
      ),
      BackupStatus.waitingForPhone => (
        Icons.wifi_find,
        'Waiting for your phone. Check that sharing is on and that both '
            'devices use the same Wi-Fi.',
      ),
      BackupStatus.running when total == null || total == 0 => (
        Icons.sync,
        'Looking for new photos',
      ),
      BackupStatus.running => (
        Icons.sync,
        'Copying ${running!.current}, ${running.filesDone} of $total done '
            '(${formatSize(running.bytesDone)} of '
            '${formatSize(running.bytesTotal)})',
      ),
      BackupStatus.blocked => (Icons.error_outline, backup.problem!),
      BackupStatus.upToDate => (
        backup.failed.isEmpty && backup.missing.isEmpty
            ? Icons.check_circle
            : Icons.error_outline,
        backup.failed.isEmpty
            ? '${backup.missing.isEmpty ? 'Up to date. ' : ''}Last checked '
                  '${_dayAndTime(context, backup.lastFinished!)}.'
            : '${countOf(backup.failed.length, 'file')} could not be copied. '
                  'The backup tries again by itself.',
      ),
    };
    final isRunning = backup.status == BackupStatus.running;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(icon),
          title: Text(text),
          subtitle: Text('${countOf(backup.count, 'file')} backed up'),
        ),
        if (backup.missing.isNotEmpty)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.folder_off_outlined),
            title: Text('Nothing found in ${_names(backup.missing)}'),
            subtitle: const Text(
              'It is empty, or was renamed, moved or deleted on the phone. If '
              'it has another name or place now, choose it again.',
            ),
          ),
        if (isRunning && total != null && total > 0)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: LinearProgressIndicator(
              value: running!.bytesTotal == 0
                  ? null
                  : (running.bytesDone / running.bytesTotal).clamp(0, 1),
            ),
          ),
        Wrap(
          spacing: 8,
          children: [
            if (backup.status == BackupStatus.otherPhone)
              FilledButton(
                onPressed: backup.turnOn,
                child: const Text('Continue the backup'),
              )
            else
              FilledButton.tonal(
                onPressed: isRunning ? null : backup.runNow,
                child: const Text('Back up now'),
              ),
            if (backup.failed.isNotEmpty)
              TextButton(
                onPressed: () => showFailures(
                  context,
                  'Some files were not copied',
                  [for (final it in backup.failed.values) it.message],
                ),
                child: const Text('Show which'),
              ),
          ],
        ),
      ],
    );
  }
}

class _Point extends StatelessWidget {
  const _Point(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('•'),
        const SizedBox(width: 8),
        Expanded(child: Text(text)),
      ],
    ),
  );
}

typedef _Choice = ({bool onlyNew, List<BackupAlbum>? albums});

class _WhichPhotos extends StatefulWidget {
  const _WhichPhotos({required this.backup, required this.folder});

  final BackupState backup;
  final String folder;

  @override
  State<_WhichPhotos> createState() => _WhichPhotosState();
}

class _WhichPhotosState extends State<_WhichPhotos> {
  var _onlyNew = false;
  late var _albums = widget.backup.albums;

  Future<void> _choose() async {
    final choice = await pickAlbums(context, widget.backup, _albums);
    if (choice != null && mounted) setState(() => _albums = choice.albums);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Which photos and videos?'),
    content: SizedBox(
      width: 480,
      child: RadioGroup<bool>(
        groupValue: _onlyNew,
        onChanged: (value) => setState(() => _onlyNew = value ?? false),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'They are copied to ${widget.folder}, with a folder for each '
              'folder on the phone.',
            ),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_albumNames(_albums)),
              trailing: TextButton(
                onPressed: _choose,
                child: const Text('Choose folders'),
              ),
            ),
            const Divider(),
            const RadioListTile(
              contentPadding: EdgeInsets.zero,
              value: false,
              title: Text('Old and new ones'),
              subtitle: Text('The first time can take hours.'),
            ),
            const RadioListTile(
              contentPadding: EdgeInsets.zero,
              value: true,
              title: Text('Only new ones from now on'),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () =>
            Navigator.pop(context, (onlyNew: _onlyNew, albums: _albums)),
        child: const Text('Turn on'),
      ),
    ],
  );
}
