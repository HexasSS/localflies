import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'pc_state.dart';
import 'thumbnail.dart';

/// One file or folder among thumbnails.
class EntryTile extends StatelessWidget {
  const EntryTile({
    super.key,
    required this.state,
    required this.entry,
    required this.isSelected,
    required this.onTap,
    this.checkbox,
    this.badge,
    this.detail,
    this.tooltip,
  });

  final PcState state;
  final RemoteEntry entry;
  final bool isSelected;
  final VoidCallback? onTap;

  /// Null for what cannot be selected.
  final Widget? checkbox;

  /// Shown in the other corner.
  final Widget? badge;

  /// A second line, below the name.
  final String? detail;

  /// The name when null.
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: isSelected ? colors.secondaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Positioned.fill(
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _preview()),
                    const SizedBox(height: 4),
                    Tooltip(
                      message: tooltip ?? entry.name,
                      child: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                      ),
                    ),
                    if (detail case final detail?)
                      Text(
                        detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (checkbox case final checkbox?)
            Positioned(
              top: 8,
              left: 8,
              // A background, so that it shows on any picture.
              child: ColoredBox(
                color: colors.surface.withValues(alpha: 0.7),
                child: checkbox,
              ),
            ),
          if (badge case final badge?)
            Positioned(
              top: 8,
              right: 8,
              child: ColoredBox(
                color: colors.surface.withValues(alpha: 0.7),
                child: badge,
              ),
            ),
        ],
      ),
    );
  }

  Widget _preview() {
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
          Thumbnail(state: state, entry: entry),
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
}

/// Says that the photo backup has this file.
class BackedUpMark extends StatelessWidget {
  const BackedUpMark({super.key});

  @override
  Widget build(BuildContext context) => const Tooltip(
    message:
        'Backed up: the backup folder on this computer has a file with the '
        'same name, size and date',
    child: Icon(Icons.backup, size: 20, semanticLabel: 'Backed up'),
  );
}
