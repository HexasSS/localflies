import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/pc_client.dart';
import '../core/storage_scan.dart';
import 'browser.dart';
import 'files_view.dart';
import 'pc_state.dart';
import 'photos_view.dart';
import 'treemap.dart';

enum _Section { folders, largest, kinds }

const _kindNames = {
  FileKind.photo: 'Photos',
  FileKind.video: 'Videos',
  FileKind.audio: 'Audio',
  FileKind.document: 'Documents',
  FileKind.app: 'App installers',
  FileKind.archive: 'Archives',
  FileKind.other: 'Other',
};

/// Shows what fills the phone: large folders, large files and file types.
class StorageView extends StatefulWidget {
  const StorageView({super.key, required this.state, required this.selection});

  final PcState state;
  final Selection selection;

  @override
  State<StorageView> createState() => _StorageViewState();
}

class _StorageViewState extends State<StorageView> {
  static const _pollEvery = Duration(milliseconds: 700);

  StorageStatus? _status;
  String? _error;
  Timer? _poll;
  _Section _section = _Section.folders;

  String _path = '';
  List<StorageEntry>? _folder;
  FileKind? _kind;
  List<RemoteEntry>? _largest;
  String? _contentError;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_reload);
    _refresh((client) => client.storageStatus());
  }

  /// Something was moved, renamed or deleted, here or in another tab.
  Future<void> _reload() async {
    if (_status?.finished == null) return;
    await _refresh((client) => client.storageStatus());
    if (mounted && _error == null) await _load();
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_reload);
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _refresh(
    Future<StorageStatus> Function(PcClient) request,
  ) async {
    _poll?.cancel();
    try {
      final status = await widget.state.ask(request);
      if (!mounted) return;
      final isNew = status.finished != _status?.finished;
      if (_status?.finished == null && status.scanned.length == 1) {
        // A list with only the internal storage in it would say nothing.
        _path = status.scanned.keys.single;
      }
      setState(() {
        _status = status;
        _error = null;
      });
      if (status.state == ScanState.running) {
        _poll?.cancel();
        _poll = Timer(
          _pollEvery,
          () => _refresh((client) => client.storageStatus()),
        );
      } else if (isNew && status.finished != null) {
        await _load();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is FriendlyException && error.status == 404
            ? 'The app on the phone is older than this one. Update it to see '
                  'its storage.'
            : explain(error);
      });
    }
  }

  void _scan() => _refresh((client) => client.scanStorage());

  /// Shows the change in the list. Sizes stay as the last scan found them.
  void _reload() {
    if (_status?.finished != null) _load(keep: true);
  }

  /// Loads what the current section shows. With [keep], the old list stays
  /// until the new one is here.
  Future<void> _load({bool keep = false}) async {
    final request = ++_request;
    final section = _section;
    setState(() {
      _contentError = null;
      if (!keep) _folder = null;
      if (!keep) _largest = null;
    });
    try {
      switch (section) {
        case _Section.folders:
          final path = _path;
          final entries = await widget.state.ask(
            (client) => client.storageFolder(path),
          );
          if (!mounted || request != _request) return;
          setState(() => _folder = entries);
        case _Section.largest:
          final kind = _kind;
          final files = await widget.state.ask(
            (client) => client.largestFiles(kind),
          );
          if (!mounted || request != _request) return;
          setState(() => _largest = files);
        case _Section.kinds:
      }
    } catch (error) {
      if (!mounted || request != _request) return;
      if (error is FriendlyException && error.status == 409) {
        // The phone app was restarted and no longer has the scan.
        return _refresh((client) => client.storageStatus());
      }
      setState(() => _contentError = explain(error));
    }
  }

  /// Loads another place because the person went there. All tabs share the
  /// selection, so a scan that ends in the background must not clear it.
  void _goTo(_Section section) {
    widget.selection.clear();
    _section = section;
    _load();
  }

  void _open(String path) {
    _path = path;
    _goTo(_Section.folders);
  }

  void _showLargest(FileKind? kind) {
    _kind = kind;
    _goTo(_Section.largest);
  }

  void _tapFile(RemoteEntry file, List<RemoteEntry> all) {
    if (!file.isPicture && !file.isMovie) {
      widget.selection.toggle(file);
      return;
    }
    final viewable = [
      for (final other in all)
        if (other.isPicture || other.isMovie) other,
    ];
    showViewer(context, widget.state, viewable, viewable.indexOf(file));
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    if (_error case final error?) {
      return LoadError(
        message: error,
        onRetry: () => _refresh((client) => client.storageStatus()),
      );
    }
    if (status == null) return const Center(child: CircularProgressIndicator());
    if (status.finished == null) return _firstScan(status);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
          child: _header(status),
        ),
        Expanded(
          child: switch (_section) {
            _Section.folders => _folders(),
            _Section.largest => _largestFiles(),
            _Section.kinds => _kinds(status),
          },
        ),
      ],
    );
  }

  Widget _firstScan(StorageStatus status) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (status.state == ScanState.running) ...[
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(_progress(status)),
            const SizedBox(height: 16),
            TextButton(onPressed: _cancel, child: const Text('Cancel')),
          ] else ...[
            Text(
              status.state == ScanState.failed
                  ? 'The scan stopped before it was complete.'
                  : 'See which folders and files take the most space. '
                        'Scanning only reads, it changes nothing.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _scan, child: const Text('Scan the phone')),
          ],
        ],
      ),
    ),
  );

  void _cancel() => _refresh((client) => client.cancelStorageScan());

  static String _count(int files) => '$files ${files == 1 ? 'file' : 'files'}';

  static String _progress(StorageStatus status) =>
      'Scanning: ${_count(status.files)}, ${formatSize(status.bytes)}';

  Widget _header(StorageStatus status) {
    final running = status.state == ScanState.running;
    final at = status.finished!;
    String two(int value) => '$value'.padLeft(2, '0');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final MapEntry(key: name, value: space) in status.volumes.entries)
          _SpaceBar(
            name: name,
            space: space,
            visible: status.scanned[name] ?? 0,
            trash: status.trash[name] ?? 0,
          ),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SegmentedButton<_Section>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: _Section.folders, label: Text('Folders')),
                ButtonSegment(
                  value: _Section.largest,
                  label: Text('Largest files'),
                ),
                ButtonSegment(value: _Section.kinds, label: Text('File types')),
              ],
              selected: {_section},
              onSelectionChanged: (chosen) => _goTo(chosen.single),
            ),
            if (running) ...[
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              Text(_progress(status)),
              TextButton(onPressed: _cancel, child: const Text('Cancel')),
            ] else ...[
              Text(
                status.state == ScanState.failed
                    ? 'The new scan failed. These are older results.'
                    : 'Scanned ${at.year}-${two(at.month)}-${two(at.day)} '
                          '${two(at.hour)}:${two(at.minute)}',
              ),
              TextButton.icon(
                onPressed: _scan,
                icon: const Icon(Icons.refresh),
                label: const Text('Scan again'),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _content<T>(
    List<T>? items,
    String whenEmpty,
    Widget Function(List<T>) build,
  ) {
    if (_contentError case final error?) {
      return LoadError(message: error, onRetry: _load);
    }
    if (items == null) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty) return Center(child: Text(whenEmpty));
    return ListenableBuilder(
      listenable: widget.selection,
      builder: (context, _) => build(items),
    );
  }

  Widget _folders() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: PathBar(path: _path, onOpen: _open),
      ),
      Expanded(
        child: _content(_folder, 'This folder is empty.', (entries) {
          final total = entries.fold(0, (sum, entry) => sum + entry.bytes);
          final files = [
            for (final entry in entries)
              if (!entry.entry.isFolder) entry.entry,
          ];
          final list = ListView.builder(
            itemExtent: 56,
            itemCount: entries.length,
            itemBuilder: (context, index) =>
                _folderRow(entries[index], total, files),
          );
          final map = Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Treemap(tiles: _tiles(entries, files)),
          );
          return LayoutBuilder(
            builder: (context, constraints) => constraints.maxWidth >= 1000
                ? Row(
                    children: [
                      Expanded(child: list),
                      Expanded(child: map),
                    ],
                  )
                : Column(
                    children: [
                      Expanded(flex: 3, child: list),
                      Expanded(flex: 2, child: map),
                    ],
                  ),
          );
        }),
      ),
    ],
  );

  /// The largest items as boxes. The rest share one box.
  List<TreemapTile> _tiles(
    List<StorageEntry> entries,
    List<RemoteEntry> files,
  ) {
    const most = 60;
    final sized = [
      for (final entry in entries)
        if (entry.bytes > 0 && entry.isSizeKnown) entry,
    ];
    final rest = sized.skip(most).fold(0, (sum, entry) => sum + entry.bytes);
    return [
      for (final StorageEntry(:entry, :bytes) in sized.take(most))
        TreemapTile(
          label: entry.name,
          detail: formatSize(bytes),
          value: bytes,
          isFolder: entry.isFolder,
          onTap: () =>
              entry.isFolder ? _open(entry.path) : _tapFile(entry, files),
        ),
      if (rest > 0)
        TreemapTile(
          label: '${sized.length - most} smaller items',
          detail: formatSize(rest),
          value: rest,
          isFolder: false,
        ),
    ]..sort((a, b) => b.value.compareTo(a.value));
  }

  Widget _folderRow(StorageEntry item, int total, List<RemoteEntry> files) {
    final entry = item.entry;
    final share = total == 0 ? 0.0 : item.bytes / total;
    return ListTile(
      dense: true,
      minTileHeight: 56,
      selected: widget.selection.contains(entry),
      // The phone's storage as a whole is not offered as one selection.
      leading: _path.isEmpty
          ? const Icon(Icons.smartphone)
          : _mark(entry, enabled: !item.closed),
      title: Text(entry.name, overflow: TextOverflow.ellipsis),
      subtitle: item.closed
          ? const Text('Closed by Android')
          : item.unscanned
          ? const Text('Not in the last scan')
          : null,
      trailing: !item.isSizeKnown
          ? const Text('Size unknown')
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (entry.isFolder) Text(_count(item.files)),
                const SizedBox(width: 12),
                SizedBox(
                  width: 90,
                  child: LinearProgressIndicator(value: share),
                ),
                SizedBox(
                  width: 44,
                  child: Text(
                    '${(share * 100).round()}%',
                    textAlign: TextAlign.end,
                  ),
                ),
                SizedBox(
                  width: 76,
                  child: Text(formatSize(item.bytes), textAlign: TextAlign.end),
                ),
              ],
            ),
      onTap: item.closed
          ? null
          : () => entry.isFolder ? _open(entry.path) : _tapFile(entry, files),
    );
  }

  Widget _mark(RemoteEntry entry, {bool enabled = true}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Checkbox(
        semanticLabel: 'Select ${entry.name}',
        value: widget.selection.contains(entry),
        onChanged: enabled ? (_) => widget.selection.toggle(entry) : null,
      ),
      Icon(
        entry.isFolder
            ? Icons.folder
            : entry.isMovie
            ? Icons.movie_outlined
            : entry.isPicture
            ? Icons.image_outlined
            : Icons.insert_drive_file_outlined,
      ),
    ],
  );

  Widget _largestFiles() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final kind in [null, ...FileKind.values])
              ChoiceChip(
                label: Text(kind == null ? 'All' : _kindNames[kind]!),
                selected: _kind == kind,
                onSelected: (_) => _showLargest(kind),
              ),
          ],
        ),
      ),
      Expanded(
        child: _content(
          _largest,
          'No files of this type.',
          (files) => ListView.builder(
            itemExtent: 60,
            itemCount: files.length,
            itemBuilder: (context, index) => _fileRow(files[index], files),
          ),
        ),
      ),
    ],
  );

  Widget _fileRow(RemoteEntry file, List<RemoteEntry> all) {
    final folder = file.path.substring(0, file.path.lastIndexOf('/'));
    return ListTile(
      dense: true,
      selected: widget.selection.contains(file),
      leading: _mark(file),
      title: Text(file.name, overflow: TextOverflow.ellipsis),
      subtitle: Text(folder, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(formatSize(file.size)),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Show in its folder',
            icon: const Icon(Icons.folder_open),
            onPressed: () => _open(folder),
          ),
        ],
      ),
      onTap: () => _tapFile(file, all),
    );
  }

  Widget _kinds(StorageStatus status) {
    final kinds = status.kinds.entries.toList()
      ..sort((a, b) => b.value.bytes.compareTo(a.value.bytes));
    final total = kinds.fold(0, (sum, kind) => sum + kind.value.bytes);
    return ListView(
      children: [
        for (final MapEntry(key: kind, value: size) in kinds)
          ListTile(
            title: Text(_kindNames[kind]!),
            subtitle: Text(_count(size.files)),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 200,
                  child: LinearProgressIndicator(
                    value: total == 0 ? 0 : size.bytes / total,
                  ),
                ),
                SizedBox(
                  width: 80,
                  child: Text(formatSize(size.bytes), textAlign: TextAlign.end),
                ),
              ],
            ),
            onTap: () => _showLargest(kind),
          ),
      ],
    );
  }
}

/// How full one storage is, and how much of that the scan could see.
class _SpaceBar extends StatelessWidget {
  const _SpaceBar({
    required this.name,
    required this.space,
    required this.visible,
    required this.trash,
  });

  final String name;
  final VolumeSpace space;
  final int visible;
  final int trash;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hidden = max(0, space.total - space.free - visible - trash);
    final parts = [
      ('Your files', visible, colors.primary),
      if (trash > 0) ('Trash', trash, colors.error),
      ('Apps and system', hidden, colors.tertiary),
      ('Free', space.free, colors.surfaceContainerHighest),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$name, ${formatSize(space.total)}'),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: SizedBox(
              height: 12,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (_, bytes, color) in parts)
                    // Flex takes whole numbers, and megabytes are fine enough.
                    Expanded(
                      flex: bytes ~/ 1000000,
                      child: ColoredBox(color: color),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 16,
            children: [
              for (final (label, bytes, color) in parts)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text('$label ${formatSize(bytes)}'),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}
