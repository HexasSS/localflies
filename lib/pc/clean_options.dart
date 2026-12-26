import 'package:material_ui/material_ui.dart';

import '../core/models.dart';

/// In which order the Clean page lists files.
enum CleanOrder {
  largest('Largest first'),
  smallest('Smallest first'),
  newest('Newest first'),
  oldest('Oldest first'),
  name('By name');

  const CleanOrder(this.label);

  final String label;

  List<RemoteEntry> sort(List<RemoteEntry> files) =>
      _sorted(files, (file) => file, (file) => file.size);

  /// Sorts groups of the same content by the space that deleting all but one
  /// frees, or by the file that comes first in each.
  List<List<RemoteEntry>> sortGroups(List<List<RemoteEntry>> groups) => _sorted(
    groups,
    (group) => group.first,
    (group) => group.first.size * (group.length - 1),
  );

  List<T> _sorted<T>(
    List<T> items,
    RemoteEntry Function(T) file,
    int Function(T) bytes,
  ) {
    int compare(T a, T b) => switch (this) {
      largest => bytes(b).compareTo(bytes(a)),
      smallest => bytes(a).compareTo(bytes(b)),
      newest => file(b).modified!.compareTo(file(a).modified!),
      oldest => file(a).modified!.compareTo(file(b).modified!),
      name => file(a).name.toLowerCase().compareTo(file(b).name.toLowerCase()),
    };
    return [...items]..sort((a, b) {
      final order = compare(a, b);
      // Otherwise equal ones could change places on every reload.
      return order != 0 ? order : file(a).path.compareTo(file(b).path);
    });
  }
}

/// Chooses the order, and between a list and thumbnails.
class CleanOptions extends StatelessWidget {
  const CleanOptions({
    super.key,
    required this.order,
    required this.thumbnails,
    required this.onOrder,
    required this.onThumbnails,
  });

  final CleanOrder order;
  final bool thumbnails;
  final ValueChanged<CleanOrder> onOrder;
  final ValueChanged<bool> onThumbnails;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      DropdownButton<CleanOrder>(
        value: order,
        onChanged: (value) {
          if (value != null) onOrder(value);
        },
        items: [
          for (final value in CleanOrder.values)
            DropdownMenuItem(value: value, child: Text(value.label)),
        ],
      ),
      const SizedBox(width: 8),
      IconButton(
        tooltip: thumbnails ? 'Show as list' : 'Show thumbnails',
        onPressed: () => onThumbnails(!thumbnails),
        icon: Icon(thumbnails ? Icons.view_list : Icons.grid_view),
      ),
    ],
  );
}
