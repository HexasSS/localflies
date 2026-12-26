import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../core/connection_retry.dart';
import '../core/models.dart';
import 'actions.dart';
import 'clean_view.dart';
import 'dialogs.dart';
import 'files_view.dart';
import 'move_to_pc.dart';
import 'pc_state.dart';
import 'phone_scan.dart';
import 'photos_view.dart';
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
  static const _trashTab = 4;

  final _selection = Selection();
  late final _scan = PhoneScan(state);
  int _tab = 0;

  PcState get state => widget.state;

  @override
  void dispose() {
    _selection.dispose();
    _scan.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    if (state.copier != null) return;
    final items = _selection.items;
    final folder = await getDirectoryPath(confirmButtonText: 'Copy here');
    if (folder == null || !mounted || state.copier != null) return;
    Clash? forAll;
    String message;
    var showFolder = true;
    try {
      final result = await state.copy(items, folder, (path) async {
        if (forAll case final answer?) return answer;
        final (answer, all) = await _askClash(path);
        if (all) forAll = answer;
        return answer;
      });
      _selection.clear();
      message = copySummary(result);
      if (result.failed.isNotEmpty && mounted) {
        await showFailures(
          context,
          'Some files were not copied',
          result.failed,
        );
      }
    } on CopyCancelled {
      message = 'Copy cancelled. Files that were finished are kept.';
    } catch (error) {
      message = explain(error);
      showFolder = false;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        // With an action it would stay, and hold back every later message.
        persist: false,
        action: showFolder
            ? SnackBarAction(
                label: 'Open folder',
                onPressed: () => _openFolder(folder),
              )
            : null,
      ),
    );
  }

  static Future<void> _openFolder(String folder) async {
    final command = Platform.isWindows ? 'explorer.exe' : 'xdg-open';
    await Process.start(command, [folder], mode: ProcessStartMode.detached);
  }

  Future<(Clash, bool)> _askClash(String path) async {
    if (!mounted) return (Clash.skip, true);
    return askClash(
      context,
      name: p.basename(path),
      question: 'What should happen to the file on this computer?',
    );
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
              FilesView(state: state, selection: _selection),
              StorageView(state: state, selection: _selection, scan: _scan),
              CleanView(
                state: state,
                selection: _selection,
                scan: _scan,
                onOpenTrash: () => _open(_trashTab),
              ),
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
      final progress = copier.progress;
      children = [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                progress.filesTotal == 0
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
                    : (progress.bytesDone / progress.bytesTotal).clamp(0, 1),
              ),
            ],
          ),
        ),
        const SizedBox(width: 16),
        TextButton(onPressed: copier.cancel, child: const Text('Cancel')),
      ];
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
                onPressed: _copy,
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

/// What is selected, by path.
class Selection extends ChangeNotifier {
  final _items = <String, RemoteEntry>{};

  List<RemoteEntry> get items => _items.values.toList();
  bool contains(RemoteEntry entry) => _items.containsKey(entry.path);

  void toggle(RemoteEntry entry) {
    if (_items.remove(entry.path) == null) _items[entry.path] = entry;
    notifyListeners();
  }

  void addAll(List<RemoteEntry> entries) {
    for (final entry in entries) {
      _items[entry.path] = entry;
    }
    notifyListeners();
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
