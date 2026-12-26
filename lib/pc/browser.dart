import 'package:material_ui/material_ui.dart';

import '../core/copier.dart';
import '../core/models.dart';
import 'actions.dart';
import 'backup_view.dart';
import 'clean_view.dart';
import 'files_view.dart';
import 'move_to_pc.dart';
import 'pc_state.dart';
import 'phone_scan.dart';
import 'photos_view.dart';
import 'search_view.dart';
import 'storage_view.dart';
import 'trash_view.dart';

/// Shows the phone's photos and folders, and copies what is selected.
class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, required this.state});

  final PcState state;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  static const _filesTab = 1;
  static const _trashTab = 6;

  final _selection = Selection();
  late final _scan = PhoneScan(state);
  int _tab = 0;

  /// A folder that another view wants to see in Files.
  final _folderToShow = ValueNotifier<String?>(null);

  PcState get state => widget.state;

  @override
  void dispose() {
    _selection.dispose();
    _scan.dispose();
    _folderToShow.dispose();
    super.dispose();
  }

  Future<void> _forget() async {
    final forget = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Forget ${state.client!.phone.name}?'),
        content: const Text(
          'You will need to pair again. Files you copied stay on this '
          'computer.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (forget ?? false) await state.forgetPhone();
  }

  void _open(int tab) => setState(() {
    _tab = tab;
    _selection.clear();
  });

  void _showFolder(String path) {
    _open(_filesTab);
    // Cleared first, so that the same folder can be asked for again.
    _folderToShow.value = null;
    _folderToShow.value = path;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    // Here, messages appear above the bar instead of covering its buttons.
    bottomNavigationBar: ListenableBuilder(
      listenable: Listenable.merge([state, _selection]),
      builder: (_, _) => _bottomBar(),
    ),
    body: Row(
      children: [
        NavigationRail(
          selectedIndex: _tab,
          labelType: NavigationRailLabelType.all,
          // A low window does not fit every destination.
          scrollable: true,
          onDestinationSelected: _open,
          destinations: const [
            NavigationRailDestination(
              icon: Icon(Icons.photo_library_outlined),
              selectedIcon: Icon(Icons.photo_library),
              label: Text('Photos'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.folder_outlined),
              selectedIcon: Icon(Icons.folder),
              label: Text('Files'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.search),
              label: Text('Search'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.pie_chart_outline),
              selectedIcon: Icon(Icons.pie_chart),
              label: Text('Storage'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.cleaning_services_outlined),
              selectedIcon: Icon(Icons.cleaning_services),
              label: Text('Clean'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.backup_outlined),
              selectedIcon: Icon(Icons.backup),
              label: Text('Backup'),
            ),
            NavigationRailDestination(
              icon: Icon(Icons.delete_outline),
              selectedIcon: Icon(Icons.delete),
              label: Text('Trash'),
            ),
          ],
          trailing: IconButton(
            tooltip: 'Forget this phone',
            icon: const Icon(Icons.link_off),
            onPressed: _forget,
          ),
        ),
        const VerticalDivider(width: 1),
        Expanded(
          child: IndexedStack(
            index: _tab,
            children: [
              PhotosView(state: state, selection: _selection),
              FilesView(
                state: state,
                selection: _selection,
                folderToShow: _folderToShow,
              ),
              SearchView(
                state: state,
                selection: _selection,
                onShowFolder: _showFolder,
              ),
              StorageView(state: state, selection: _selection, scan: _scan),
              CleanView(
                state: state,
                selection: _selection,
                scan: _scan,
                onOpenTrash: () => _open(_trashTab),
              ),
              BackupView(backup: state.backup, windows: state.windows),
              // Built when opened, so that it is never out of date.
              if (_tab == _trashTab)
                TrashView(state: state)
              else
                const SizedBox.shrink(),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _bottomBar() {
    final copier = state.copier;
    if (copier == null && _selection.items.isEmpty) {
      return const SizedBox.shrink();
    }
    final List<Widget> children;
    if (copier != null) {
      return CopyBar(copier: copier);
    } else {
      final items = _selection.items;
      final count = items.length;
      // The size of a folder is not known here.
      final size = items.any((item) => item.isFolder)
          ? ''
          : ', ${formatSize(items.fold(0, (sum, item) => sum + item.size))}';
      children = [
        Text('$count selected$size'),
        const SizedBox(width: 16),
        Expanded(
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton(
                onPressed: _selection.clear,
                child: const Text('Clear selection'),
              ),
              TextButton.icon(
                onPressed: () => moveSelected(context, state, _selection),
                icon: const Icon(Icons.drive_file_move_outlined),
                label: const Text('Move'),
              ),
              if (count == 1)
                TextButton.icon(
                  onPressed: () => renameSelected(context, state, _selection),
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('Rename'),
                ),
              TextButton.icon(
                onPressed: () => trashSelected(context, state, _selection),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Delete'),
              ),
              // Folders stay, because files may be added while they are copied.
              if (!items.any((item) => item.isFolder))
                TextButton.icon(
                  onPressed: () => copyThenDelete(context, state, _selection),
                  icon: const Icon(Icons.drive_file_move_rtl_outlined),
                  label: const Text('Copy, then delete'),
                ),
              FilledButton.icon(
                onPressed: () => copyToComputer(context, state, _selection),
                icon: const Icon(Icons.download),
                label: const Text('Copy to this computer'),
              ),
            ],
          ),
        ),
      ];
    }
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(children: children),
      ),
    );
  }
}

/// How far the running copy is, with a way to cancel it.
class CopyBar extends StatelessWidget {
  const CopyBar({super.key, required this.copier});

  final RunningCopy copier;

  @override
  Widget build(BuildContext context) {
    final progress = copier.progress;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    progress.isTrashing
                        ? 'Moving the originals to the trash on your phone'
                        : progress.filesTotal == 0
                        ? 'Preparing to copy'
                        : '${progress.isChecking ? 'Checking' : 'Copying'} '
                              '${progress.current} '
                              '(${formatSize(progress.bytesDone)} of '
                              '${formatSize(progress.bytesTotal)})',
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: progress.bytesTotal == 0
                        ? null
                        : (progress.bytesDone / progress.bytesTotal).clamp(
                            0,
                            1,
                          ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 16),
            if (!progress.isTrashing)
              TextButton(onPressed: copier.cancel, child: const Text('Cancel')),
          ],
        ),
      ),
    );
  }
}

/// What is selected, by path.
class Selection extends ChangeNotifier {
  final _items = <String, RemoteEntry>{};

  List<RemoteEntry> get items => _items.values.toList();
  bool contains(RemoteEntry entry) => _items.containsKey(entry.path);

  void toggle(RemoteEntry entry) {
    if (_items.remove(entry.path) == null) _add(entry);
    notifyListeners();
  }

  void addAll(List<RemoteEntry> entries) {
    entries.forEach(_add);
    notifyListeners();
  }

  /// A folder and something inside it are never selected together: moving both
  /// would take the item out of its folder. The later choice counts.
  void _add(RemoteEntry entry) {
    final path = entry.path;
    // Thousands can be selected at once, so the folders above are looked up,
    // and only a folder is compared with everything.
    for (
      var i = path.lastIndexOf('/');
      i > 0;
      i = path.lastIndexOf('/', i - 1)
    ) {
      _items.remove(path.substring(0, i));
    }
    if (entry.isFolder) {
      _items.removeWhere((other, _) => other.startsWith('$path/'));
    }
    _items[path] = entry;
  }

  /// Forgets what is no longer at these paths. The phone's storage does not
  /// tell upper from lower case.
  void drop(Iterable<String> paths) {
    final gone = {for (final path in paths) path.toLowerCase()};
    final before = _items.length;
    _items.removeWhere((path, _) => gone.contains(path.toLowerCase()));
    if (_items.length != before) notifyListeners();
  }

  void clear() {
    if (_items.isEmpty) return;
    _items.clear();
    notifyListeners();
  }
}

String formatSize(int bytes) {
  if (bytes < 1000) return '$bytes B';
  var value = bytes / 1000;
  for (final unit in ['kB', 'MB']) {
    if (value < 999.5) {
      return '${value.toStringAsFixed(value < 10 ? 1 : 0)} $unit';
    }
    value /= 1000;
  }
  return '${value.toStringAsFixed(1)} GB';
}

/// Shown instead of content when a request failed.
class LoadError extends StatelessWidget {
  const LoadError({super.key, required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.tonal(
            onPressed: onRetry,
            child: const Text('Try again'),
          ),
        ],
      ),
    ),
  );
}
