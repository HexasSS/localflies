import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/pc_client.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'pc_state.dart';
import 'thumbnail.dart';

/// What was deleted and can still be restored.
class TrashView extends StatefulWidget {
  const TrashView({super.key, required this.state});

  final PcState state;

  @override
  State<TrashView> createState() => _TrashViewState();
}

class _TrashViewState extends State<TrashView> {
  List<TrashedItem>? _items;
  final _selected = <String>{};
  String? _error;
  int _request = 0;

  PcState get state => widget.state;

  @override
  void initState() {
    super.initState();
    state.changes.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    state.changes.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final request = ++_request;
    setState(() => _error = null);
    try {
      final items = await state.ask((client) => client.listTrash());
      if (!mounted || request != _request) return;
      setState(() {
        _items = items;
        _selected.retainAll({for (final item in items) item.id});
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() {
        _items = null;
        _selected.clear();
        _error = explain(error);
      });
    }
  }

  List<TrashedItem> get _chosen => [
    for (final item in _items ?? const <TrashedItem>[])
      if (_selected.contains(item.id)) item,
  ];

  static int _size(List<TrashedItem> items) =>
      items.fold(0, (sum, item) => sum + item.entry.size);

  Future<void> _restore() async {
    final items = _chosen;
    await _change(
      'Restoring',
      items,
      (client) => client.restore([for (final item in items) item.id]),
      (done) {
        final renamed = done.where((result) {
          final item = items.firstWhere((item) => item.id == result.path);
          return result.newPath != item.original;
        }).length;
        return [
          'Restored ${countOf(done.length, 'item')}',
          if (renamed > 0) '$renamed renamed, because the name was taken',
        ].join(', ');
      },
    );
  }

  /// Cannot be undone, so the person confirms exactly what goes.
  Future<void> _delete(List<TrashedItem> items, {required String title}) async {
    final files = items.fold(0, (sum, item) => sum + item.fileCount);
    final confirmed = await confirm(
      context,
      title: title,
      message:
          '${countOf(files, 'file')} (${formatSize(_size(items))}) will be '
          'deleted from your phone for good. This cannot be undone.',
      action: 'Delete forever',
      isPermanent: true,
    );
    if (!confirmed || !mounted) return;
    await _change(
      'Deleting',
      items,
      (client) => client.deleteForever([for (final item in items) item.id]),
      (done) => 'Deleted ${countOf(done.length, 'item')} for good',
    );
  }

  Future<void> _change(
    String label,
    List<TrashedItem> items,
    Future<List<ChangeResult>> Function(PcClient client) request,
    String Function(List<ChangeResult> done) summary,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    void say(String message) =>
        messenger.showSnackBar(SnackBar(content: Text(message)));
    try {
      final results = await withProgress(
        context,
        label,
        () => state.change(request),
      );
      final failed = [
        for (final result in results)
          if (!result.isDone)
            '${items.firstWhere((item) => item.id == result.path).entry.name}: '
                '${result.error}',
      ];
      say(
        [
          summary([
            for (final result in results)
              if (result.isDone) result,
          ]),
          if (failed.isNotEmpty) '${failed.length} failed',
        ].join(', '),
      );
      if (failed.isNotEmpty && mounted) {
        await showFailures(context, 'Some items were not changed', failed);
      }
    } catch (error) {
      say(explain(error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final chosen = _chosen;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 12, 4),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 8,
            children: [
              Text(
                items == null || items.isEmpty
                    ? 'Trash'
                    : 'Trash: ${countOf(items.length, 'item')}, '
                          '${formatSize(_size(items))}',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (chosen.isNotEmpty) ...[
                    Text('${chosen.length} selected'),
                    FilledButton.icon(
                      onPressed: _restore,
                      icon: const Icon(Icons.restore),
                      label: const Text('Restore'),
                    ),
                    TextButton(
                      onPressed: () => _delete(
                        chosen,
                        title:
                            'Delete ${countOf(chosen.length, 'item')} forever?',
                      ),
                      child: const Text('Delete forever'),
                    ),
                  ],
                  if (items != null && items.isNotEmpty)
                    TextButton.icon(
                      onPressed: () =>
                          _delete(items, title: 'Empty the trash?'),
                      icon: const Icon(Icons.delete_forever),
                      label: const Text('Empty trash'),
                    ),
                  IconButton(
                    tooltip: 'Refresh',
                    onPressed: _load,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(child: _content()),
      ],
    );
  }

  Widget _content() {
    if (_error case final error?) {
      return LoadError(message: error, onRetry: _load);
    }
    final items = _items;
    if (items == null) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty) return const Center(child: Text('The trash is empty.'));
    return ListView.builder(
      itemExtent: 72,
      itemCount: items.length,
      itemBuilder: (context, index) => _row(items[index]),
    );
  }

  Widget _row(TrashedItem item) {
    final entry = item.entry;
    final selected = _selected.contains(item.id);
    void toggle() => setState(() {
      if (!_selected.remove(item.id)) _selected.add(item.id);
    });
    final date = item.trashed;
    String two(int value) => '$value'.padLeft(2, '0');
    return ListTile(
      selected: selected,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Checkbox(
            semanticLabel: 'Select ${entry.name}',
            value: selected,
            onChanged: (_) => toggle(),
          ),
          const SizedBox(width: 8),
          SizedBox.square(
            dimension: 40,
            child: !entry.isFolder && (entry.isPicture || entry.isMovie)
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Thumbnail(state: state, entry: entry),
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
      subtitle: Text(
        'Was in ${item.original.substring(0, item.original.lastIndexOf('/'))}',
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Text(
        '${formatSize(entry.size)}    '
        '${date.year}-${two(date.month)}-${two(date.day)}',
      ),
      onTap: toggle,
    );
  }
}
