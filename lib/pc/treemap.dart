import 'dart:math';

import 'package:material_ui/material_ui.dart';

/// Splits [area] into one rectangle per value, sized in proportion and as
/// square as possible. [values] must be positive and sorted, largest first.
List<Rect> squarify(List<double> values, Rect area) {
  final result = <Rect>[];
  final sum = values.fold(0.0, (total, value) => total + value);
  if (sum <= 0 || area.isEmpty) {
    return List.filled(values.length, Rect.zero);
  }
  final scale = area.width * area.height / sum;
  final sizes = [for (final value in values) value * scale];
  var left = area;
  var start = 0;
  while (start < sizes.length) {
    final side = min(left.width, left.height);
    var end = start + 1;
    var row = sizes[start];
    // Add to the row for as long as that makes its worst shape squarer.
    while (end < sizes.length &&
        _worst(sizes[start], sizes[end], row + sizes[end], side) <=
            _worst(sizes[start], sizes[end - 1], row, side)) {
      row += sizes[end++];
    }
    final depth = side <= 0 ? 0.0 : row / side;
    final wide = left.width >= left.height;
    var offset = wide ? left.top : left.left;
    for (final size in sizes.sublist(start, end)) {
      final length = depth <= 0 ? 0.0 : size / depth;
      result.add(
        wide
            ? Rect.fromLTWH(left.left, offset, depth, length)
            : Rect.fromLTWH(offset, left.top, length, depth),
      );
      offset += length;
    }
    left = wide
        ? Rect.fromLTRB(
            min(left.left + depth, left.right),
            left.top,
            left.right,
            left.bottom,
          )
        : Rect.fromLTRB(
            left.left,
            min(left.top + depth, left.bottom),
            left.right,
            left.bottom,
          );
    start = end;
  }
  return result;
}

/// The most stretched shape in a row, as long side over short side.
double _worst(double largest, double smallest, double sum, double side) {
  final square = sum * sum;
  final edge = side * side;
  return max(edge * largest / square, square / (edge * smallest));
}

class TreemapTile {
  const TreemapTile({
    required this.label,
    required this.detail,
    required this.value,
    required this.isFolder,
    this.onTap,
  });

  final String label;
  final String detail;
  final int value;
  final bool isFolder;
  final VoidCallback? onTap;
}

/// Boxes whose area shows how large each item is.
class Treemap extends StatelessWidget {
  const Treemap({super.key, required this.tiles});

  /// Largest first, none of them empty.
  final List<TreemapTile> tiles;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final places = squarify([
        for (final tile in tiles) tile.value.toDouble(),
      ], Offset.zero & constraints.biggest);
      return Stack(
        children: [
          for (final (index, tile) in tiles.indexed)
            Positioned.fromRect(
              rect: places[index],
              child: _box(context, tile, places[index].size),
            ),
        ],
      );
    },
  );

  Widget _box(BuildContext context, TreemapTile tile, Size size) {
    final colors = Theme.of(context).colorScheme;
    final (fill, ink) = tile.isFolder
        ? (colors.secondaryContainer, colors.onSecondaryContainer)
        : (colors.surfaceContainerHighest, colors.onSurface);
    return Tooltip(
      message: '${tile.label}\n${tile.detail}',
      child: Padding(
        padding: const EdgeInsets.all(1),
        child: Material(
          color: fill,
          borderRadius: BorderRadius.circular(min(4, size.shortestSide / 4)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: tile.onTap,
            child: size.width < 64 || size.height < 44
                ? const SizedBox.expand()
                : Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(
                      '${tile.label}\n${tile.detail}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(color: ink),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
