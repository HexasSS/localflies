import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../core/connection_retry.dart';
import '../core/copier.dart';
import '../core/file_reader.dart';
import '../core/models.dart';
import 'browser.dart';
import 'pc_state.dart';

/// Lets the person drag [entry] to a Windows folder, together with everything
/// else that is selected if [entry] is part of the selection.
///
/// Windows asks for the content only after the drop, so nothing is copied for
/// a drag that ends nowhere. Folders cannot be dragged out, because Windows
/// wants to know every file before the drag starts.
class DragOut extends StatelessWidget {
  const DragOut({
    super.key,
    required this.state,
    required this.selection,
    required this.entry,
    required this.child,
  });

  final PcState state;
  final Selection selection;
  final RemoteEntry entry;
  final Widget child;

  /// Marks drags that started in this app.
  static const ownDrag = 'localfiles';

  @override
  Widget build(BuildContext context) {
    // Only Windows can ask for a file's content later.
    if (defaultTargetPlatform != TargetPlatform.windows || entry.isFolder) {
      return child;
    }
    return DragItemWidget(
      allowedOperations: () => [DropOperation.copy],
      dragItemProvider: (_) => _item(entry, safeWindowsName(entry.name)),
      child: DraggableWidget(
        onDragConfiguration: (configuration, _) {
          if (!selection.contains(entry)) return configuration;
          final image = configuration.items.single.image;
          final others = [
            for (final other in selection.items)
              if (!other.isFolder && other.path != entry.path) other,
          ];
          // Photos from different folders can have the same name.
          final names = distinctNames([
            entry.name,
            for (final other in others) other.name,
          ]);
          return DragConfiguration(
            allowedOperations: configuration.allowedOperations,
            items: [
              ...configuration.items,
              for (final (index, other) in others.indexed)
                DragConfigurationItem(
                  item: _item(other, names[index + 1]),
                  image: image,
                ),
            ],
          );
        },
        child: child,
      ),
    );
  }

  DragItem _item(RemoteEntry entry, String name) {
    final item = DragItem(localData: ownDrag, suggestedName: name);
    item.addVirtualFile(
      format: const SimpleFileFormat(
        mimeTypes: ['application/octet-stream'],
        fallbackFormats: ['application/octet-stream'],
      ),
      storageSuggestion: VirtualFileStorage.temporaryFile,
      provider: (sinkProvider, progress) {
        final connection = ConnectionRetry(
          client: () => state.client,
          reconnect: state.relocate,
        );
        progress.onCancel.addListener(connection.cancel);
        final sink = sinkProvider(fileSize: entry.size);
        unawaited(
          readFile(
            entry,
            connection,
            sink.add,
          ).then((_) => sink.close(), onError: sink.addError),
        );
      },
    );
    return item;
  }
}

/// Accepts files and folders dragged in from Windows.
class DropIn extends StatefulWidget {
  const DropIn({
    super.key,
    required this.label,
    required this.onDrop,
    required this.child,
  });

  /// Shown while something hovers, for example "Copy to Camera".
  final String label;

  /// Gets the paths on this computer. Null refuses drops.
  final void Function(List<String> paths)? onDrop;
  final Widget child;

  @override
  State<DropIn> createState() => _DropInState();
}

class _DropInState extends State<DropIn> {
  bool _hovering = false;

  void _setHovering(bool hovering) {
    if (mounted && hovering != _hovering) setState(() => _hovering = hovering);
  }

  DropOperation _onDropOver(DropOverEvent event) {
    final items = event.session.items;
    final isAccepted =
        widget.onDrop != null &&
        event.session.allowedOperations.contains(DropOperation.copy) &&
        items.isNotEmpty &&
        items.every(
          (item) =>
              item.localData != DragOut.ownDrag &&
              item.canProvide(Formats.fileUri),
        );
    _setHovering(isAccepted);
    return isAccepted ? DropOperation.copy : DropOperation.none;
  }

  Future<void> _onPerformDrop(PerformDropEvent event) async {
    // Read everything first. Windows takes the data back when this returns.
    final paths = await Future.wait([
      for (final item in event.session.items)
        if (item.dataReader case final reader?) _path(reader),
    ]);
    _setHovering(false);
    final found = paths.nonNulls.toList();
    if (found.isNotEmpty) widget.onDrop?.call(found);
  }

  static Future<String?> _path(DataReader reader) {
    final path = Completer<String?>();
    final progress = reader.getValue(
      Formats.fileUri,
      (uri) => path.complete(
        uri == null ? null : withoutTrailingSeparator(uri.toFilePath()),
      ),
      onError: (_) => path.complete(null),
    );
    if (progress == null && !path.isCompleted) path.complete(null);
    return path.future;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DropRegion(
      formats: const [Formats.fileUri],
      hitTestBehavior: HitTestBehavior.opaque,
      onDropOver: _onDropOver,
      onDropLeave: (_) => _setHovering(false),
      onDropEnded: (_) => _setHovering(false),
      onPerformDrop: _onPerformDrop,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_hovering)
            IgnorePointer(
              child: Container(
                margin: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: colors.primaryContainer.withValues(alpha: 0.85),
                  border: Border.all(color: colors.primary, width: 2),
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Text(
                  widget.label,
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(color: colors.onPrimaryContainer),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Windows gives folders with a separator at the end, which would hide their
/// name.
String withoutTrailingSeparator(String path) =>
    path.length > 3 && path.endsWith(Platform.pathSeparator)
    ? path.substring(0, path.length - 1)
    : path;
