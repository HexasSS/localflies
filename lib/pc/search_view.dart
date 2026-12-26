import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/file_search.dart';
import '../core/models.dart';
import '../core/storage_scan.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'drag_drop.dart';
import 'pc_state.dart';
import 'phone_scan.dart';
import 'photos_view.dart';
import 'thumbnail.dart';

const _kinds = {
  null: 'All types',
  FileKind.photo: 'Photos',
  FileKind.video: 'Videos',
  FileKind.audio: 'Audio',
  FileKind.document: 'Documents',
  FileKind.app: 'Apps',
  FileKind.archive: 'Archives',
  FileKind.other: 'Other',
};

enum _Size {
  any('Any size'),
  small('Under 1 MB', max: 1000000),
  over1('Over 1 MB', min: 1000000),
  over10('Over 10 MB', min: 10000000),
  over100('Over 100 MB', min: 100000000),
  over1000('Over 1 GB', min: 1000000000);

  const _Size(this.label, {this.min, this.max});

  final String label;
  final int? min;
  final int? max;
}

enum _Age {
  any('Any date'),
  week('Last 7 days', days: 7),
  month('Last 30 days', days: 30),
  year('Last 365 days', days: 365),
  older('Over a year old'),
  chosen('Choose dates');

  const _Age(this.label, {this.days});

  final String label;
  final int? days;
}

const _orders = {
  SearchOrder.newest: 'Newest first',
  SearchOrder.oldest: 'Oldest first',
  SearchOrder.largest: 'Largest first',
  SearchOrder.name: 'By name',
};

String _day(DateTime date) {
  String two(int value) => '$value'.padLeft(2, '0');
  return '${date.year}-${two(date.month)}-${two(date.day)}';
}

/// Finds files anywhere on the phone. The phone does the looking.
class SearchView extends StatefulWidget {
  const SearchView({
    super.key,
    required this.state,
    required this.selection,
    required this.onShowFolder,
  });

  final PcState state;
  final Selection selection;

  /// Opens a folder of the phone in the Files view.
  final ValueChanged<String> onShowFolder;

  @override
  State<SearchView> createState() => _SearchViewState();
}

class _SearchViewState extends State<SearchView> {
  final _text = TextEditingController();
  FileKind? _kind;
  _Size _size = _Size.any;
  _Age _age = _Age.any;
  DateTimeRange? _range;
  SearchOrder _order = SearchOrder.newest;

  /// The last search that was sent. Null before the first one.
  SearchQuery? _sent;
  SearchResult? _result;
  String? _error;
  int _request = 0;

  /// Ends the request that is on its way.
  Completer<void>? _stop;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_onChange);
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_onChange);
    _stop?.complete();
    _text.dispose();
    super.dispose();
  }

  // The list stays while it loads, so the scroll position does too.
  void _onChange() {
    if (_sent != null) _load();
  }

  SearchQuery get _query {
    final now = DateTime.now();
    final range = _age == _Age.chosen ? _range : null;
    return SearchQuery(
      text: _text.text.trim(),
      kind: _kind,
      minBytes: _size.min,
      maxBytes: _size.max,
      from:
          range?.start ??
          (_age.days == null ? null : now.subtract(Duration(days: _age.days!))),
      // The last chosen day counts as a whole.
      before: range != null
          ? DateTime(range.end.year, range.end.month, range.end.day + 1)
          : _age == _Age.older
          ? now.subtract(const Duration(days: 365))
          : null,
      order: _order,
    );
  }

  /// Searches for what is filled in now.
  void _search() {
    final query = _query;
    // What was selected would be out of sight.
    widget.selection.clear();
    setState(() {
      _sent = query.isEmpty ? null : query;
      _result = null;
      _error = null;
    });
    if (_sent != null) {
      _load();
    } else {
      // Also drops the answer to an earlier search that is still on its way.
      _request++;
      _stop?.complete();
      _stop = null;
    }
  }

  Future<void> _load() async {
    final request = ++_request;
    final query = _sent!;
    _stop?.complete();
    final stop = _stop = Completer<void>();
    setState(() => _error = null);
    try {
      final result = await widget.state.ask(
        (client) => client.search(query, stop: stop.future),
      );
      if (!mounted || request != _request) return;
      setState(() => _result = result);
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() => _error = explainOlderPhone(error));
    }
  }

  Future<void> _chooseAge(_Age age) async {
    if (age == _Age.chosen) {
      final range = await showDateRangePicker(
        context: context,
        firstDate: DateTime(1970),
        lastDate: DateTime.now(),
        initialDateRange: _range,
        helpText: 'Changed between',
      );
      if (range == null || !mounted) return;
      _range = range;
    }
    _age = age;
    _search();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _text,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _search(),
              decoration: InputDecoration(
                hintText: 'Search by name',
                border: const OutlineInputBorder(),
                prefixIcon: const Icon(Icons.search),
                suffixIcon: TextButton(
                  onPressed: _search,
                  child: const Text('Search'),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final MapEntry(key: kind, value: label) in _kinds.entries)
                  ChoiceChip(
                    label: Text(label),
                    selected: _kind == kind,
                    onSelected: (_) {
                      _kind = kind;
                      _search();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              runSpacing: 8,
              children: [
                _menu(_Size.values, _size, (size) => size.label, (size) {
                  _size = size;
                  _search();
                }),
                _menu(
                  _Age.values,
                  _age,
                  (age) => age == _Age.chosen && _age == age && _range != null
                      ? '${_day(_range!.start)} to ${_day(_range!.end)}'
                      : age.label,
                  _chooseAge,
                ),
                _menu(SearchOrder.values, _order, (order) => _orders[order]!, (
                  order,
                ) {
                  _order = order;
                  _search();
                }),
              ],
            ),
          ],
        ),
      ),
      Expanded(child: _content()),
    ],
  );

  Widget _menu<T>(
    List<T> values,
    T selected,
    String Function(T) label,
    ValueChanged<T> onChosen,
  ) => DropdownButton<T>(
    value: selected,
    onChanged: (value) {
      if (value != null) onChosen(value);
    },
    items: [
      for (final value in values)
        DropdownMenuItem(value: value, child: Text(label(value))),
    ],
  );

  Widget _content() {
    if (_error case final error?) {
      return LoadError(message: error, onRetry: _load);
    }
    if (_sent == null) {
      return const Center(
        child: Text('Type part of a name, or choose a type, size or date.'),
      );
    }
    final result = _result;
    if (result == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final entries = result.entries;
    if (entries.isEmpty) {
      return const Center(child: Text('Nothing was found.'));
    }
    return ListenableBuilder(
      listenable: widget.selection,
      builder: (context, _) {
        final all = _outermost(entries);
        final allSelected = all.every(widget.selection.contains);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      result.total > entries.length
                          ? 'Showing ${entries.length} of ${result.total} '
                                'found. Narrow the search to see the rest.'
                          : '${countOf(result.total, 'item')} found',
                    ),
                  ),
                  TextButton(
                    onPressed: () => allSelected
                        ? widget.selection.clear()
                        : widget.selection.addAll(all),
                    child: Text(
                      allSelected
                          ? 'Select none'
                          : 'Select all ${entries.length} shown',
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemExtent: 64,
                itemCount: entries.length,
                itemBuilder: (context, index) => DragOut(
                  state: widget.state,
                  selection: widget.selection,
                  entry: entries[index],
                  child: _row(entries[index], entries),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Without what is inside a folder that is also listed. It goes along with
  /// the folder, and would fail when moved or deleted a second time.
  static List<RemoteEntry> _outermost(List<RemoteEntry> entries) {
    final folders = {
      for (final entry in entries)
        if (entry.isFolder) entry.path,
    };
    bool isInside(String path) {
      for (
        var i = path.lastIndexOf('/');
        i > 0;
        i = path.lastIndexOf('/', i - 1)
      ) {
        if (folders.contains(path.substring(0, i))) return true;
      }
      return false;
    }

    return [
      for (final entry in entries)
        if (!isInside(entry.path)) entry,
    ];
  }

  void _tap(RemoteEntry entry, List<RemoteEntry> all) {
    if (entry.isFolder) {
      widget.onShowFolder(entry.path);
    } else if (entry.isPicture || entry.isMovie) {
      final viewable = [
        for (final other in all)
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

  Widget _row(RemoteEntry entry, List<RemoteEntry> all) {
    final folder = entry.path.substring(0, entry.path.lastIndexOf('/'));
    return ListTile(
      dense: true,
      minTileHeight: 64,
      selected: widget.selection.contains(entry),
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Checkbox(
            semanticLabel: 'Select ${entry.name}',
            value: widget.selection.contains(entry),
            onChanged: (_) => widget.selection.toggle(entry),
          ),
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
      subtitle: Text(folder, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${entry.isFolder ? '' : '${formatSize(entry.size)}    '}'
            '${_day(entry.modified!)}',
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Show in Files',
            onPressed: () => widget.onShowFolder(folder),
            icon: const Icon(Icons.folder_open),
          ),
        ],
      ),
      onTap: () => _tap(entry, all),
    );
  }
}
