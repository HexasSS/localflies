import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/duplicates.dart';
import '../core/models.dart';
import '../core/pc_client.dart';
import '../core/storage_scan.dart';
import 'actions.dart';
import 'browser.dart';
import 'clean_options.dart';
import 'dialogs.dart';
import 'entry_tile.dart';
import 'pc_state.dart';
import 'phone_scan.dart';
import 'photos_view.dart';
import 'thumbnail.dart';

/// Files with the same content. It has a selection of its own, because these
/// files are deleted in their own way: one of each always stays.
class DuplicatesView extends StatefulWidget {
  const DuplicatesView({
    super.key,
    required this.state,
    required this.scan,
    this.order = CleanOrder.largest,
    this.thumbnails = false,
    this.options,
  });

  final PcState state;
  final PhoneScan scan;
  final CleanOrder order;
  final bool thumbnails;

  /// Changes [order] and [thumbnails].
  final Widget? options;

  @override
  State<DuplicatesView> createState() => _DuplicatesViewState();
}

class _DuplicatesViewState extends State<DuplicatesView> {
  static const _pollEvery = Duration(milliseconds: 700);

  final _selection = Selection();
  DuplicateStatus? _status;
  String? _error;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_refresh);
    _refresh();
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_refresh);
    _poll?.cancel();
    _selection.dispose();
    super.dispose();
  }

  Future<void> _refresh() => _ask((client) => client.duplicates());

  /// The phone scans first, and goes on when this page is closed.
  Future<void> _search() async {
    await _ask((client) => client.findDuplicates());
    // The other pages show the new scan too.
    if (mounted) await widget.scan.refresh();
  }

  Future<void> _cancel() => _ask((client) => client.cancelDuplicates());

  Future<void> _ask(Future<DuplicateStatus> Function(PcClient) request) async {
    _poll?.cancel();
    try {
      final status = await widget.state.ask(request);
      if (!mounted) return;
      final isNew = status.finished != _status?.finished;
      setState(() {
        _status = status;
        _error = null;
      });
      if (status.state == ScanState.running) {
        _poll?.cancel();
        _poll = Timer(_pollEvery, _refresh);
        return;
      }
      // Only new results are selected in advance. After that, what the person
      // selects counts.
      if (isNew) {
        _selectExtra();
      } else {
        _keepValid();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = explainOlderPhone(error));
    }
  }

  void _selectExtra() {
    _selection
      ..clear()
      ..addAll([for (final group in _status!.groups) ...group.skip(1)]);
  }

  /// Drops files that are gone, and frees one in groups that would be deleted
  /// completely because the file that was to stay is gone.
  void _keepValid() {
    final still = [
      for (final group in _status!.groups)
        ...group.every(_selection.contains)
            ? group.skip(1)
            : group.where(_selection.contains),
    ];
    _selection
      ..clear()
      ..addAll(still);
  }

  Future<void> _trash() async {
    final files = _selection.items;
    final confirmed = await confirm(
      context,
      title: 'Delete ${countOf(files.length, 'extra file')}?',
      message:
          'One of each stays on your phone. The others go to the trash, where '
          'you can restore them. They keep using space until you delete them '
          'from the trash.',
      action: 'Move to trash',
    );
    // A copy may have started from a drag meanwhile.
    if (!confirmed || !mounted || widget.state.copier != null) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final results = await withProgress(
        context,
        'Moving to trash',
        () => widget.state.change(
          (client) =>
              client.trashDuplicates([for (final file in files) file.path]),
        ),
      );
      if (!mounted) return;
      await reportChanges(context, messenger, results, 'Moved to trash:');
    } catch (error) {
      messenger.showSnackBar(SnackBar(content: Text(explain(error))));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error case final error?) {
      return LoadError(message: error, onRetry: _refresh);
    }
    final status = _status;
    if (status == null) return const Center(child: CircularProgressIndicator());
    if (status.state == ScanState.running) return _searching(status);
    if (status.finished == null) return _firstSearch(status);
    final groups = widget.order.sortGroups(status.groups);
    return ListenableBuilder(
      listenable: Listenable.merge([_selection, widget.state]),
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: _header(status),
          ),
          Expanded(
            child: groups.isEmpty
                ? const Center(child: Text('No duplicates found.'))
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 16),
                    itemCount: groups.length,
                    itemBuilder: (context, index) => _group(groups[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _searching(DuplicateStatus status) => Center(
    child: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LinearProgressIndicator(
            value: status.bytesTotal == 0
                ? null
                : (status.bytesDone / status.bytesTotal).clamp(0, 1),
          ),
          const SizedBox(height: 16),
          Text(
            status.bytesTotal == 0
                ? 'Looking for new files first'
                : 'Comparing files: ${formatSize(status.bytesDone)} of '
                      '${formatSize(status.bytesTotal)}',
          ),
          const SizedBox(height: 16),
          TextButton(onPressed: _cancel, child: const Text('Cancel')),
        ],
      ),
    ),
  );

  Widget _firstSearch(DuplicateStatus status) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            status.state == ScanState.failed
                ? 'The search stopped before it was complete.'
                : 'Find files with exactly the same content, whatever their '
                      'names are. The phone reads them completely, so this can '
                      'take some minutes. It changes nothing.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _search,
            child: const Text('Find duplicates'),
          ),
        ],
      ),
    ),
  );

  Widget _header(DuplicateStatus status) {
    final selected = _selection.items;
    final size = selected.fold(0, (sum, file) => sum + file.size);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'These files have exactly the same content. One of each always '
          'stays. If you delete the one in WhatsApp, it may no longer open in '
          'your chats.',
        ),
        if (status.state == ScanState.failed)
          const Text('The new search failed. These are older results.'),
        if (status.groups.length >= DuplicateStatus.mostGroups)
          Text(
            'These are the ${status.groups.length} groups that take the most '
            'space. The next ones follow once these are gone.',
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: selected.isEmpty || widget.state.copier != null
                  ? null
                  : _trash,
              icon: const Icon(Icons.delete_outline),
              label: Text(
                selected.isEmpty
                    ? 'Nothing selected'
                    : 'Delete ${countOf(selected.length, 'extra file')}, '
                          '${formatSize(size)}',
              ),
            ),
            if (selected.isEmpty)
              TextButton(
                onPressed: status.groups.isEmpty ? null : _selectExtra,
                child: const Text('Select extra files'),
              )
            else
              TextButton(
                onPressed: _selection.clear,
                child: const Text('Select none'),
              ),
            TextButton.icon(
              onPressed: _search,
              icon: const Icon(Icons.refresh),
              label: const Text('Search again'),
            ),
            ?widget.options,
          ],
        ),
      ],
    );
  }

  Widget _group(List<RemoteEntry> files) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        child: Text(
          '${files.length} times ${formatSize(files.first.size)}',
          style: Theme.of(context).textTheme.titleSmall,
        ),
      ),
      if (widget.thumbnails)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final file in files)
                SizedBox(width: 170, height: 210, child: _tile(file, files)),
            ],
          ),
        )
      else
        for (final file in files) _row(file, files),
    ],
  );

  Widget _tile(RemoteEntry file, List<RemoteEntry> group) => EntryTile(
    key: ValueKey(file.path),
    state: widget.state,
    entry: file,
    isSelected: _selection.contains(file),
    onTap: _onTap(file, group),
    checkbox: _checkbox(file, group),
    // The folder tells the files of a group apart.
    detail:
        '${_selection.contains(file) ? '' : 'Stays, '}'
        '${_folder(file).split('/').last}',
    tooltip: file.path,
  );

  /// The last one that stays cannot be selected.
  bool _canChange(RemoteEntry file, List<RemoteEntry> group) =>
      _selection.contains(file) ||
      group.where((other) => !_selection.contains(other)).length > 1;

  Widget _checkbox(RemoteEntry file, List<RemoteEntry> group) => Checkbox(
    semanticLabel: 'Delete ${file.path}',
    value: _selection.contains(file),
    onChanged: _canChange(file, group) ? (_) => _selection.toggle(file) : null,
  );

  VoidCallback? _onTap(RemoteEntry file, List<RemoteEntry> group) =>
      file.isPicture || file.isMovie
      ? () => showViewer(context, widget.state, _selection, [file], 0)
      : _canChange(file, group)
      ? () => _selection.toggle(file)
      : null;

  static String _folder(RemoteEntry file) =>
      file.path.substring(0, file.path.lastIndexOf('/'));

  Widget _row(RemoteEntry file, List<RemoteEntry> group) {
    final date = file.modified!;
    String two(int value) => '$value'.padLeft(2, '0');
    return ListTile(
      dense: true,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _checkbox(file, group),
          const SizedBox(width: 8),
          SizedBox.square(
            dimension: 40,
            child: file.isPicture || file.isMovie
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Thumbnail(state: widget.state, entry: file),
                  )
                : const Icon(Icons.insert_drive_file_outlined),
          ),
        ],
      ),
      title: Text(file.name, overflow: TextOverflow.ellipsis),
      subtitle: Text(_folder(file), overflow: TextOverflow.ellipsis),
      trailing: Text(
        '${_selection.contains(file) ? '' : 'Stays    '}'
        '${date.year}-${two(date.month)}-${two(date.day)}',
      ),
      onTap: _onTap(file, group),
    );
  }
}
