import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'actions.dart';
import 'browser.dart';
import 'pc_state.dart';

/// Lets the person choose a folder on the phone. Null when they gave up.
/// Folders in [hidden] are not offered.
Future<String?> pickFolder(
  BuildContext context,
  PcState state, {
  required String title,
  required String action,
  Set<String> hidden = const {},
}) => showDialog<String>(
  context: context,
  builder: (context) => _FolderPicker(state, title, action, hidden),
);

class _FolderPicker extends StatefulWidget {
  const _FolderPicker(this.state, this.title, this.action, this.hidden);

  final PcState state;
  final String title;
  final String action;
  final Set<String> hidden;

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  String _path = '';
  List<RemoteEntry>? _folders;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_reload);
    _open('');
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_reload);
    super.dispose();
  }

  void _reload() => _open(_path);

  Future<void> _open(String path) async {
    final request = ++_request;
    setState(() {
      _path = path;
      _folders = null;
      _error = null;
    });
    try {
      final entries = await widget.state.ask((client) => client.list(path));
      if (!mounted || request != _request) return;
      setState(() {
        _folders = [
          for (final entry in entries)
            if (entry.isFolder &&
                !entry.name.startsWith('.') &&
                !widget.hidden.contains(entry.path))
              entry,
        ];
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() => _error = explain(error));
    }
  }

  String get _parent =>
      _path.contains('/') ? _path.substring(0, _path.lastIndexOf('/')) : '';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 480,
      height: 400,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'Up',
                onPressed: _path.isEmpty ? null : () => _open(_parent),
                icon: const Icon(Icons.arrow_upward),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _path.isEmpty ? 'Phone' : _path,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const Divider(),
          Expanded(child: _content()),
        ],
      ),
    ),
    actions: [
      // Folders cannot be made next to the storage roots.
      TextButton(
        onPressed: _path.isEmpty
            ? null
            : () => newFolder(context, widget.state, _path),
        child: const Text('New folder'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _path.isEmpty ? null : () => Navigator.pop(context, _path),
        child: Text(widget.action),
      ),
    ],
  );

  Widget _content() {
    if (_error case final error?) {
      return LoadError(message: error, onRetry: _reload);
    }
    final folders = _folders;
    if (folders == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (folders.isEmpty) {
      return const Center(child: Text('No folders here.'));
    }
    return ListView.builder(
      itemCount: folders.length,
      itemBuilder: (context, index) => ListTile(
        leading: const Icon(Icons.folder),
        title: Text(folders[index].name, overflow: TextOverflow.ellipsis),
        onTap: () => _open(folders[index].path),
      ),
    );
  }
}
