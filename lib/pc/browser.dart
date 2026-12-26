import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../core/connection_retry.dart';
import '../core/copier.dart';
import '../core/models.dart';
import 'files_view.dart';
import 'pc_state.dart';
import 'photos_view.dart';

/// Shows the phone's photos and folders, and copies what is selected.
class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, required this.state});

  final PcState state;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  final _selection = Selection();
  int _tab = 0;

  PcState get state => widget.state;

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    if (state.copier != null) return;
    final items = _selection.items;
    final folder = await getDirectoryPath(confirmButtonText: 'Copy here');
    if (folder == null || !mounted || state.copier != null) return;
    await _run(
      (onClash) => state.copy(items, folder, onClash),
      clashQuestion: 'What should happen to the file on this computer?',
      action: SnackBarAction(
        label: 'Open folder',
        onPressed: () => _openFolder(folder),
      ),
      onCopied: _selection.clear,
    );
  }

  Future<void> _copyToPhone(List<String> paths, String folder) async {
    if (state.copier != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Wait until the current copy is finished.'),
        ),
      );
      return;
    }
    await _run(
      (onClash) => state.copyToPhone(paths, folder, onClash),
      clashQuestion:
          'What should happen to the file on the phone? A replaced file goes '
          "to the phone's trash.",
    );
  }

  /// Runs a copy in either direction, and tells how it ended.
  Future<void> _run(
    Future<CopyProgress> Function(Future<Clash> Function(String path)) copy, {
    required String clashQuestion,
    SnackBarAction? action,
    VoidCallback? onCopied,
  }) async {
    Clash? forAll;
    String message;
    var showAction = true;
    try {
      final result = await copy((path) async {
        if (forAll case final answer?) return answer;
        final (answer, all) = await _askClash(path, clashQuestion);
        if (all) forAll = answer;
        return answer;
      });
      onCopied?.call();
      message = _summary(result);
      if (result.failed.isNotEmpty && mounted) {
        await _showFailures(result.failed);
      }
    } on CopyCancelled {
      message = 'Copy cancelled. Files that were finished are kept.';
    } catch (error) {
      message = explain(error);
      showAction = false;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), action: showAction ? action : null),
    );
  }

  static String _summary(CopyProgress result) {
    final copied = result.filesDone - result.skipped;
    return [
      'Copied $copied ${copied == 1 ? 'file' : 'files'}',
      if (result.skipped > 0) '${result.skipped} skipped',
      if (result.failed.isNotEmpty) '${result.failed.length} failed',
    ].join(', ');
  }

  static Future<void> _openFolder(String folder) async {
    final command = Platform.isWindows ? 'explorer.exe' : 'xdg-open';
    await Process.start(command, [folder], mode: ProcessStartMode.detached);
  }

  Future<(Clash, bool)> _askClash(String path, String question) async {
    if (!mounted) return (Clash.skip, true);
    var all = false;
    final answer = await showDialog<Clash>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text('${p.basename(path)} already exists'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(question),
              const SizedBox(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Do the same for the rest of this copy'),
                value: all,
                onChanged: (value) => setState(() => all = value ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, Clash.replace),
              child: const Text('Replace it'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, Clash.skip),
              child: const Text('Skip'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, Clash.keepBoth),
              child: const Text('Keep both'),
            ),
          ],
        ),
      ),
    );
    return (answer ?? Clash.skip, all);
  }

  Future<void> _showFailures(List<String> failures) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Some files were not copied'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(child: Text(failures.join('\n'))),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    ),
  );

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

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Row(
      children: [
        NavigationRail(
          selectedIndex: _tab,
          labelType: NavigationRailLabelType.all,
          onDestinationSelected: (tab) => setState(() {
            _tab = tab;
            _selection.clear();
          }),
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
          ],
          trailing: IconButton(
            tooltip: 'Forget this phone',
            icon: const Icon(Icons.link_off),
            onPressed: _forget,
          ),
        ),
        const VerticalDivider(width: 1),
        Expanded(
          child: Column(
            children: [
              Expanded(
                child: IndexedStack(
                  index: _tab,
                  children: [
                    PhotosView(state: state, selection: _selection),
                    FilesView(
                      state: state,
                      selection: _selection,
                      onCopyToPhone: _copyToPhone,
                    ),
                  ],
                ),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([state, _selection]),
                builder: (context, _) => _bottomBar(context),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _bottomBar(BuildContext context) {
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
                    : 'Copying ${progress.current} '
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
      final count = _selection.items.length;
      children = [
        Text('$count selected'),
        const Spacer(),
        TextButton(
          onPressed: _selection.clear,
          child: const Text('Clear selection'),
        ),
        const SizedBox(width: 8),
        FilledButton.icon(
          onPressed: _copy,
          icon: const Icon(Icons.download),
          label: const Text('Copy to this computer'),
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
