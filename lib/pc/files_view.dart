import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'actions.dart';
import 'browser.dart';
import 'drag_drop.dart';
import 'pc_state.dart';
import 'photos_view.dart';
import 'thumbnail.dart';

/// Walks through the phone's folders.
class FilesView extends StatefulWidget {
  const FilesView({
    super.key,
    required this.state,
    required this.selection,
    this.folderToShow,
  });

  final PcState state;
  final Selection selection;

  /// Opens the folder that this is set to.
  final ValueListenable<String?>? folderToShow;

  @override
  State<FilesView> createState() => _FilesViewState();
}

class _FilesViewState extends State<FilesView> {
  String _path = '';
  List<RemoteEntry>? _entries;
  String? _error;
  int _request = 0;

  /// Show large previews instead of the list.
  bool _thumbnails = false;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_refresh);
    widget.folderToShow?.addListener(_show);
    _open('');
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_refresh);
    widget.folderToShow?.removeListener(_show);
    super.dispose();
  }

  void _show() {
    if (widget.folderToShow!.value case final path?) _open(path);
  }

  // The list stays while it loads, so the scroll position does too.
  void _refresh() => _open(_path, keep: true);

  Future<void> _open(String path, {bool keep = false}) async {
    final request = ++_request;
    if (path != _path) widget.selection.clear();
    setState(() {
      _path = path;
      if (!keep) _entries = null;
      _error = null;
    });
    try {
      final entries = await widget.state.ask((client) => client.list(path));
      // Ignore a slow answer for a folder the person already left.
      if (!mounted || request != _request) return;
      setState(() {
        _entries = [
          for (final entry in entries)
            if (!entry.name.startsWith('.')) entry,
        ];
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() => _error = explain(error));
    }
  }

  void _tap(RemoteEntry entry) {
    if (entry.isFolder) {
      _open(entry.path);
    } else if (entry.isPicture || entry.isMovie) {
      final viewable = [
        for (final other in _entries!)
          if (other.isPicture || other.isMovie) other,
      ];
      showViewer(
        context,
        widget.state,
        widget.selection,
        viewable,
        viewable.indexOf(entry),
      );
    } else {
      widget.selection.toggle(entry);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Row(
          children: [
            Expanded(
              child: PathBar(path: _path, onOpen: _open),
            ),
            // Nothing can be added next to the storage roots.
            if (_path.isNotEmpty) ...[
              TextButton.icon(
                onPressed: () => newFolder(context, widget.state, _path),
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('New folder'),
              ),
              TextButton.icon(
                onPressed: () => addFiles(context, widget.state, _path),
                icon: const Icon(Icons.upload_file),
                label: const Text('Add files'),
              ),
            ],
            IconButton(
              tooltip: _thumbnails ? 'Show as list' : 'Show thumbnails',
              onPressed: () => setState(() => _thumbnails = !_thumbnails),
              icon: Icon(_thumbnails ? Icons.view_list : Icons.grid_view),
            ),
            IconButton(
              tooltip: 'Refresh',
              onPressed: () => _open(_path),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
      ),
      Expanded(
        child: DropIn(
          label: 'Copy to ${_path.split('/').last}',
          // The phone's storage as a whole is no place to put files.
          onDrop: _path.isEmpty
              ? null
              : (paths) => copyToPhone(context, widget.state, paths, _path),
          child: _content(),
        ),
      ),
    ],
  );

  Widget _content() {
    if (_error case final error?) {
      return LoadError(message: error, onRetry: () => _open(_path));
    }
    final entries = _entries;
    if (entries == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (entries.isEmpty) {
      return const Center(child: Text('This folder is empty.'));
    }
    return ListenableBuilder(
      listenable: widget.selection,
      // Both build only what is on screen, so only those previews are loaded.
      builder: (context, _) => _thumbnails
          ? GridView.builder(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 170,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 0.85,
              ),
              itemCount: entries.length,
              itemBuilder: (context, index) =>
                  _draggable(entries[index], _thumbnail(entries[index])),
            )
          : ListView.builder(
              itemExtent: 56,
              itemCount: entries.length,
              itemBuilder: (context, index) => _row(entries[index]),
            ),
    );
  }

  /// One item among the thumbnails.
  Widget _thumbnail(RemoteEntry entry) {
    final colors = Theme.of(context).colorScheme;
    final selected = widget.selection.contains(entry);
    return Material(
      key: ValueKey(entry.path),
      color: selected ? colors.secondaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Positioned.fill(
            child: InkWell(
              onTap: () => _tap(entry),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _preview(entry)),
                    const SizedBox(height: 4),
                    Tooltip(
                      message: entry.name,
                      child: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_path.isNotEmpty)
            Positioned(
              top: 8,
              left: 8,
              // A background, so that it shows on any picture.
              child: ColoredBox(
                color: colors.surface.withValues(alpha: 0.7),
                child: _checkbox(entry),
              ),
            ),
        ],
      ),
    );
  }

  Widget _preview(RemoteEntry entry) {
    if (!entry.isPicture && !entry.isMovie) {
      return Icon(
        entry.isFolder ? Icons.folder : Icons.insert_drive_file_outlined,
        size: 64,
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Thumbnail(state: widget.state, entry: entry),
          if (entry.isMovie)
            const Center(
              child: Icon(
                Icons.play_circle,
                color: Colors.white,
                size: 36,
                shadows: [Shadow(blurRadius: 6)],
              ),
            ),
        ],
      ),
    );
  }

  Widget _checkbox(RemoteEntry entry) => Checkbox(
    semanticLabel: 'Select ${entry.name}',
    value: widget.selection.contains(entry),
    onChanged: (_) => widget.selection.toggle(entry),
  );

  Widget _row(RemoteEntry entry) => _draggable(entry, _listTile(entry));

  Widget _draggable(RemoteEntry entry, Widget child) => DragOut(
    state: widget.state,
    selection: widget.selection,
    entry: entry,
    child: child,
  );

  Widget _listTile(RemoteEntry entry) => ListTile(
    selected: widget.selection.contains(entry),
    leading: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // The phone's storage as a whole is not offered as one selection.
        if (_path.isNotEmpty) _checkbox(entry),
        const SizedBox(width: 8),
        SizedBox.square(
          dimension: 40,
          child: entry.isPicture || entry.isMovie
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: Thumbnail(state: widget.state, entry: entry),
                )
              : Icon(
                  entry.isFolder
                      ? Icons.folder
                      : Icons.insert_drive_file_outlined,
                ),
        ),
      ],
    ),
    title: Text(entry.name, overflow: TextOverflow.ellipsis),
    trailing: entry.isFolder ? null : Text(_details(entry)),
    onTap: () => _tap(entry),
  );

  static String _details(RemoteEntry entry) {
    final date = entry.modified;
    if (date == null) return formatSize(entry.size);
    String two(int value) => '$value'.padLeft(2, '0');
    return '${formatSize(entry.size)}    '
        '${date.year}-${two(date.month)}-${two(date.day)}';
  }
}

/// The folders above [path], each of which can be opened.
class PathBar extends StatelessWidget {
  const PathBar({super.key, required this.path, required this.onOpen});

  final String path;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final parts = path.isEmpty ? <String>[] : path.split('/');
    return Wrap(
      children: [
        TextButton(onPressed: () => onOpen(''), child: const Text('Phone')),
        for (var i = 0; i < parts.length; i++) ...[
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Icon(Icons.chevron_right, size: 18),
          ),
          TextButton(
            onPressed: () => onOpen(parts.take(i + 1).join('/')),
            child: Text(parts[i]),
          ),
        ],
      ],
    );
  }
}
