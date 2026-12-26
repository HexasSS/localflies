import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/photo_backup.dart';
import 'backup_state.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'pc_state.dart';
import 'thumbnail.dart';

/// Which phone folders to back up. Null albums means all of them.
typedef AlbumChoice = ({List<BackupAlbum>? albums});

/// Asks which phone folders to back up, starting from [chosen]. Null when the
/// person gave up.
Future<AlbumChoice?> pickAlbums(
  BuildContext context,
  BackupState backup,
  List<BackupAlbum>? chosen,
) => showDialog<AlbumChoice>(
  context: context,
  builder: (context) => _AlbumPicker(state: backup.pc, chosen: chosen),
);

class _AlbumPicker extends StatefulWidget {
  const _AlbumPicker({required this.state, required this.chosen});

  final PcState state;
  final List<BackupAlbum>? chosen;

  @override
  State<_AlbumPicker> createState() => _AlbumPickerState();
}

class _AlbumPickerState extends State<_AlbumPicker> {
  List<Album>? _albums;
  String? _error;
  late bool _all = widget.chosen == null;
  late final _chosen = {
    for (final album in widget.chosen ?? const <BackupAlbum>[]) album.id: album,
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final albums = await widget.state.ask(
        (client) => client.albums(MediaKind.all),
      );
      if (!mounted) return;
      setState(() {
        _albums = [
          for (final album in albums)
            // The photos of others are outside the shared storage.
            if (album.cover.path.isNotEmpty) album,
        ];
      });
    } catch (error) {
      if (mounted) setState(() => _error = explain(error));
    }
  }

  void _set(BackupAlbum album, bool? on) => setState(() {
    if (on ?? false) {
      _chosen[album.id] = album;
    } else {
      _chosen.remove(album.id);
    }
  });

  Widget _tile(BackupAlbum album, String details, Widget picture) =>
      CheckboxListTile(
        value: _all || _chosen.containsKey(album.id),
        onChanged: _all ? null : (on) => _set(album, on),
        secondary: SizedBox.square(
          dimension: 48,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: picture,
          ),
        ),
        title: Text(album.name, overflow: TextOverflow.ellipsis),
        subtitle: Text(details, overflow: TextOverflow.ellipsis),
      );

  Widget _list(List<Album> albums) {
    final there = {for (final album in albums) album.id};
    // Chosen before, but moved, renamed or emptied since.
    final gone = [
      for (final album in widget.chosen ?? const <BackupAlbum>[])
        if (!there.contains(album.id)) album,
    ];
    return ListView(
      children: [
        for (final album in albums)
          _tile(
            BackupAlbum.of(album),
            '${countOf(album.count, 'file')}, ${BackupAlbum.of(album).path}',
            Thumbnail(state: widget.state, entry: album.cover),
          ),
        for (final album in gone)
          _tile(
            album,
            'Not on the phone now, ${album.path}',
            const Icon(Icons.folder_off_outlined),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final albums = _albums;
    return AlertDialog(
      title: const Text('Which folders on the phone?'),
      content: SizedBox(
        width: 520,
        height: 460,
        child: Column(
          children: [
            SwitchListTile(
              title: const Text('All folders'),
              subtitle: const Text('Also folders that are new later.'),
              value: _all,
              onChanged: (on) => setState(() => _all = on),
            ),
            const Divider(height: 1),
            Expanded(
              child: _error != null
                  ? LoadError(message: _error!, onRetry: _load)
                  : albums == null
                  ? const Center(child: CircularProgressIndicator())
                  // The tiles need a surface of their own to draw on.
                  : Material(
                      type: MaterialType.transparency,
                      child: _list(albums),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _all || (_albums != null && _chosen.isNotEmpty)
              ? () => Navigator.pop(context, (
                  albums: _all ? null : _chosen.values.toList(),
                ))
              : null,
          child: const Text('Use these folders'),
        ),
      ],
    );
  }
}
