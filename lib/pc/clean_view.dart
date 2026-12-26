import 'package:material_ui/material_ui.dart';

import '../core/cleaning.dart';
import '../core/models.dart';
import '../core/storage_scan.dart';
import 'browser.dart';
import 'clean_options.dart';
import 'dialogs.dart';
import 'duplicates_view.dart';
import 'entry_tile.dart';
import 'pc_state.dart';
import 'phone_scan.dart';
import 'photos_view.dart';
import 'thumbnail.dart';

const _groups = {
  CleanGroup.large: (Icons.sd_storage_outlined, 'Large files', null),
  CleanGroup.screenshots: (
    Icons.screenshot_outlined,
    'Screenshots',
    'Old screenshots and screen recordings.',
  ),
  CleanGroup.downloads: (
    Icons.download_outlined,
    'Downloads',
    'Old files in the Download folder. Check documents before you delete '
        'them, they may not be available again.',
  ),
  CleanGroup.installers: (
    Icons.install_mobile,
    'App installers',
    'APK files. Apps that are already installed keep working without them.',
  ),
  CleanGroup.whatsapp: (
    Icons.chat_outlined,
    'WhatsApp media',
    'Deleted media may no longer open in your chats. Chat backups are never '
        'listed here.',
  ),
};

/// The types that can be chosen in each group. The rest hold one type only.
const _kinds = {
  CleanGroup.large: FileKind.values,
  CleanGroup.screenshots: [FileKind.photo, FileKind.video],
  CleanGroup.downloads: [
    FileKind.photo,
    FileKind.video,
    FileKind.audio,
    FileKind.document,
    FileKind.archive,
    FileKind.other,
  ],
  CleanGroup.whatsapp: [
    FileKind.photo,
    FileKind.video,
    FileKind.audio,
    FileKind.document,
  ],
};

const _kindLabels = {
  FileKind.photo: 'Photos',
  FileKind.video: 'Videos',
  FileKind.audio: 'Audio',
  FileKind.document: 'Documents',
  FileKind.app: 'Apps',
  FileKind.archive: 'Archives',
  FileKind.other: 'Other',
};

const _ages = {
  0: 'Any age',
  30: 'Over 30 days',
  90: 'Over 90 days',
  182: 'Over 6 months',
  365: 'Over a year',
};

/// Suggests files to clean up. Nothing is selected until the person does it.
class CleanView extends StatefulWidget {
  const CleanView({
    super.key,
    required this.state,
    required this.selection,
    required this.scan,
    required this.onOpenTrash,
  });

  final PcState state;
  final Selection selection;
  final PhoneScan scan;
  final VoidCallback onOpenTrash;

  @override
  State<CleanView> createState() => _CleanViewState();
}

class _CleanViewState extends State<CleanView> {
  /// Null shows the duplicates.
  CleanGroup? _group = CleanGroup.large;
  CleanFilter _filter = const CleanFilter();

  /// Which type of file is shown. Null shows all.
  FileKind? _kind;
  Map<CleanGroup, FolderTotal>? _totals;
  CleanList? _list;
  CleanOrder _order = CleanOrder.largest;

  /// Null until the person chooses. Screenshots then show as thumbnails, and
  /// the rest as a list.
  bool? _chosenThumbnails;
  int _trash = 0;
  String? _error;
  int _request = 0;

  /// The paths of listed files that also are in the backup on this computer.
  final _copies = ValueNotifier<Set<String>>(const {});
  int _copiesRequest = 0;
  Object? _backupSeen;
  late final AppLifecycleListener _lifecycle;
  DateTime? _loaded;

  @override
  void initState() {
    super.initState();
    widget.scan.addListener(_onScan);
    widget.state.changes.addListener(_onChange);
    widget.state.backup.addListener(_onBackup);
    // The person may have removed copies while in another window.
    _lifecycle = AppLifecycleListener(onResume: _findCopies);
    _onScan();
  }

  @override
  void dispose() {
    widget.scan.removeListener(_onScan);
    widget.state.changes.removeListener(_onChange);
    widget.state.backup.removeListener(_onBackup);
    _lifecycle.dispose();
    _copies.dispose();
    super.dispose();
  }

  void _onScan() {
    final finished = widget.scan.status?.finished;
    if (finished == _loaded) return;
    _loaded = finished;
    if (finished != null) _reload();
  }

  /// Shows files with the same content.
  void _showDuplicates() {
    widget.selection.clear();
    setState(() => _group = null);
  }

  void _onChange() {
    if (_loaded != null) _reload();
  }

  /// A running backup tells about every file, but only its end counts here.
  void _onBackup() {
    final backup = widget.state.backup;
    final now = (backup.folder, backup.status, backup.lastFinished);
    if (now == _backupSeen) return;
    _backupSeen = now;
    _findCopies();
  }

  /// Until it is known again, nothing is marked: someone who trusts a mark may
  /// delete the only copy.
  Future<void> _findCopies() async {
    _copies.value = const {};
    final files = _list?.files;
    if (files == null) return;
    final request = ++_copiesRequest;
    final copies = await widget.state.backup.findCopies(files);
    if (!mounted || request != _copiesRequest) return;
    _copies.value = copies;
  }

  bool _isBackedUp(RemoteEntry file) => _copies.value.contains(file.path);

  void _reload() {
    _load();
    _loadTrash();
  }

  /// Apart from the rest, because listing a full trash can take long, and the
  /// page is of use without it.
  Future<void> _loadTrash() async {
    try {
      final trash = await widget.state.ask((client) => client.listTrash());
      if (!mounted) return;
      setState(() {
        _trash = trash.fold(0, (sum, item) => sum + item.entry.size);
      });
    } catch (_) {
      // The Trash page says what is wrong.
    }
  }

  Future<void> _load() async {
    final request = ++_request;
    // The duplicates load on their own, but the totals and trash do not.
    final group = _group ?? CleanGroup.large;
    final filter = _filter;
    final kind = _kind;
    setState(() => _error = null);
    try {
      final (totals, list) = await widget.state.ask(
        (client) async => (
          await client.cleanTotals(filter),
          await client.cleanFiles(group, filter, kind),
        ),
      );
      if (!mounted || request != _request) return;
      setState(() {
        _totals = totals;
        _list = list;
      });
      await _findCopies();
    } catch (error) {
      if (!mounted || request != _request) return;
      if (error is FriendlyException && error.status == 409) {
        // The phone app was restarted and no longer has the scan.
        await widget.scan.refresh();
        return;
      }
      setState(() => _error = explainOlderPhone(error));
    }
  }

  /// Shows something else. What was selected would be out of sight.
  void _show({CleanGroup? group, CleanFilter? filter}) {
    widget.selection.clear();
    setState(() {
      _group = group ?? _group;
      _filter = filter ?? _filter;
      if (group != null) _kind = null;
      _list = null;
    });
    _load();
  }

  void _showKind(FileKind? kind) {
    widget.selection.clear();
    setState(() {
      _kind = kind;
      _list = null;
    });
    _load();
  }

  @override
  Widget build(BuildContext context) => ScanGate(
    scan: widget.scan,
    reason: 'Find large, old and unneeded files.',
    builder: (context, status) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('Clean up', style: Theme.of(context).textTheme.titleLarge),
              ...scanAge(widget.scan, status),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
          child: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final group in CleanGroup.values)
                _card(
                  icon: _groups[group]!.$1,
                  label: _groups[group]!.$2,
                  detail: switch (_totals?[group]) {
                    null => '',
                    FolderTotal(files: 0) => 'Nothing found',
                    final total =>
                      '${formatSize(total.bytes)}, '
                          '${countOf(total.files, 'file')}',
                  },
                  isSelected: group == _group,
                  onTap: () => _show(group: group),
                ),
              _card(
                icon: Icons.file_copy_outlined,
                label: 'Duplicates',
                detail: 'Same content',
                isSelected: _group == null,
                onTap: _showDuplicates,
              ),
              if (_trash > 0)
                _card(
                  icon: Icons.delete_outline,
                  label: 'Trash',
                  detail: '${formatSize(_trash)} to free',
                  onTap: widget.onOpenTrash,
                ),
            ],
          ),
        ),
        Expanded(child: _content()),
      ],
    ),
  );

  Widget _card({
    required IconData icon,
    required String label,
    required String detail,
    required VoidCallback onTap,
    bool isSelected = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: isSelected,
      button: true,
      child: Material(
        color: isSelected
            ? colors.secondaryContainer
            : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 152,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon),
                  const SizedBox(height: 8),
                  Text(label, style: Theme.of(context).textTheme.titleSmall),
                  Text(detail, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool get _thumbnails => _chosenThumbnails ?? _group == CleanGroup.screenshots;

  /// The same files stay in sight, so the selection stays too.
  Widget _options() => CleanOptions(
    order: _order,
    thumbnails: _thumbnails,
    onOrder: (order) => setState(() => _order = order),
    onThumbnails: (show) => setState(() => _chosenThumbnails = show),
  );

  Widget _content() {
    if (_group == null) {
      return DuplicatesView(
        state: widget.state,
        scan: widget.scan,
        order: _order,
        thumbnails: _thumbnails,
        options: _options(),
      );
    }
    if (_error case final error?) {
      // With the filters, because another choice may be what helps.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: _controls(null, const []),
          ),
          Expanded(
            child: LoadError(message: error, onRetry: _load),
          ),
        ],
      );
    }
    final list = _list;
    if (list == null) return const Center(child: CircularProgressIndicator());
    final files = _order.sort([
      for (final file in list.files)
        if (_kind == null || FileKind.of(file) == _kind) file,
    ]);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.selection, _copies]),
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: _controls(list, files),
          ),
          Expanded(
            child: files.isEmpty
                ? const Center(child: Text('Nothing to clean up here.'))
                : _thumbnails
                ? _grid(files)
                : ListView.builder(
                    itemExtent: 64,
                    itemCount: files.length,
                    itemBuilder: (context, index) => _row(files[index], files),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _controls(CleanList? list, List<RemoteEntry> files) {
    final note = _groups[_group]!.$3;
    final allSelected =
        files.isNotEmpty && files.every(widget.selection.contains);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (note != null) Text(note),
        if (list != null && list.total.files > CleanList.most)
          Text(
            'These are the ${list.files.length} largest of '
            '${list.total.files} files. The next ones follow once these are '
            'gone.',
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (_group == CleanGroup.large)
              for (final megabytes in const [50, 100, 500, 1000])
                ChoiceChip(
                  label: Text('Over ${formatSize(megabytes * 1000000)}'),
                  selected: _filter.megabytes == megabytes,
                  onSelected: (_) => _show(
                    filter: CleanFilter(
                      megabytes: megabytes,
                      days: _filter.days,
                      otherDays: _filter.otherDays,
                    ),
                  ),
                ),
            if (_kinds[_group] case final kinds?)
              DropdownButton<FileKind?>(
                value: _kind,
                onChanged: _showKind,
                items: [
                  for (final kind in [null, ...kinds])
                    DropdownMenuItem(
                      value: kind,
                      child: Text(_kindLabels[kind] ?? 'All types'),
                    ),
                ],
              ),
            DropdownButton<int>(
              value: _filter.daysOf(_group!),
              onChanged: (days) {
                if (days != null) {
                  _show(filter: _filter.withDays(_group!, days));
                }
              },
              items: [
                for (final MapEntry(key: days, value: label) in _ages.entries)
                  DropdownMenuItem(value: days, child: Text(label)),
              ],
            ),
            _options(),
            if (files.isNotEmpty)
              TextButton(
                onPressed: () => allSelected
                    ? widget.selection.clear()
                    : widget.selection.addAll(files),
                child: Text(
                  allSelected
                      ? 'Select none'
                      : 'Select all ${files.length} shown',
                ),
              ),
          ],
        ),
      ],
    );
  }

  void _open(RemoteEntry file, List<RemoteEntry> all) {
    if (!file.isPicture && !file.isMovie) {
      widget.selection.toggle(file);
      return;
    }
    final viewable = [
      for (final other in all)
        if (other.isPicture || other.isMovie) other,
    ];
    showViewer(
      context,
      widget.state,
      widget.selection,
      viewable,
      viewable.indexOf(file),
      backedUp: _copies,
    );
  }

  Widget _grid(List<RemoteEntry> files) => GridView.builder(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 180,
      mainAxisSpacing: 6,
      crossAxisSpacing: 6,
      childAspectRatio: 0.75,
    ),
    itemCount: files.length,
    itemBuilder: (context, index) => _tile(files[index], files),
  );

  Widget _tile(RemoteEntry file, List<RemoteEntry> all) => EntryTile(
    key: ValueKey(file.path),
    state: widget.state,
    entry: file,
    isSelected: widget.selection.contains(file),
    onTap: () => _open(file, all),
    checkbox: _checkbox(file),
    badge: _isBackedUp(file) ? const BackedUpMark() : null,
    detail: '${formatSize(file.size)}, ${_day(file.modified!)}',
    tooltip: file.path,
  );

  Widget _checkbox(RemoteEntry file) => Checkbox(
    semanticLabel: 'Select ${file.name}',
    value: widget.selection.contains(file),
    onChanged: (_) => widget.selection.toggle(file),
  );

  static String _day(DateTime date) {
    String two(int value) => '$value'.padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)}';
  }

  Widget _row(RemoteEntry file, List<RemoteEntry> all) {
    return ListTile(
      dense: true,
      minTileHeight: 64,
      selected: widget.selection.contains(file),
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _checkbox(file),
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
      subtitle: Text(
        file.path.substring(0, file.path.lastIndexOf('/')),
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_isBackedUp(file)) ...[
            const BackedUpMark(),
            const SizedBox(width: 16),
          ],
          Text('${formatSize(file.size)}    ${_day(file.modified!)}'),
        ],
      ),
      onTap: () => _open(file, all),
    );
  }
}
