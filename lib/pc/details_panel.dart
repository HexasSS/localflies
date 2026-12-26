import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'browser.dart';
import 'pc_state.dart';

/// Name, size, date and what else is known about one file.
class DetailsPanel extends StatefulWidget {
  const DetailsPanel({super.key, required this.state, required this.entry});

  final PcState state;
  final RemoteEntry entry;

  @override
  State<DetailsPanel> createState() => _DetailsPanelState();
}

class _DetailsPanelState extends State<DetailsPanel> {
  late Future<FileDetails> _details = _load();

  Future<FileDetails> _load() =>
      widget.state.ask((client) => client.details(widget.entry.path));

  static String _date(DateTime date) {
    String two(int value) => '$value'.padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  static String _number(double value) =>
      value.toStringAsFixed(value == value.roundToDouble() ? 0 : 1);

  static List<(String, String)> _rows(FileDetails details) {
    final FileDetails(:width, :height, :duration, :latitude, :longitude) =
        details;
    return [
      if (width != null && height != null)
        (
          'Dimensions',
          '$width × $height (${(width * height / 1e6).toStringAsFixed(1)} MP)',
        ),
      if (duration != null)
        (
          'Length',
          '${duration.inMinutes}:'
              '${'${duration.inSeconds % 60}'.padLeft(2, '0')}',
        ),
      if (details.taken case final taken?) ('Taken', _date(taken)),
      if (details.camera case final camera?) ('Camera', camera),
      if (details.aperture case final aperture?)
        ('Aperture', 'f/${_number(aperture)}'),
      if (details.exposure case final exposure? when exposure > 0)
        (
          'Exposure',
          // Cameras name only short times as a fraction.
          exposure <= 0.25
              ? '1/${(1 / exposure).round()} s'
              : '${_number(exposure)} s',
        ),
      if (details.iso case final iso?) ('ISO', '$iso'),
      if (details.focalLength case final length?)
        ('Focal length', '${_number(length)} mm'),
      if (latitude != null && longitude != null)
        (
          'Location',
          '${latitude.toStringAsFixed(5)}, ${longitude.toStringAsFixed(5)}',
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final theme = Theme.of(context);
    Widget row((String, String) item) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(item.$1, style: theme.textTheme.labelMedium),
          Text(item.$2),
        ],
      ),
    );
    final slash = entry.path.lastIndexOf('/');
    return Material(
      color: theme.colorScheme.surfaceContainer,
      // So that a name or a place can be copied.
      child: SelectionArea(
        child: FutureBuilder(
          future: _details,
          builder: (context, snapshot) => ListView(
            padding: const EdgeInsets.all(16),
            children: [
              row(('Name', entry.name)),
              if (slash > 0) row(('Folder', entry.path.substring(0, slash))),
              row(('Size', '${formatSize(entry.size)} (${entry.size} bytes)')),
              if (entry.modified case final modified?)
                row(('Modified', _date(modified))),
              if (snapshot.data case final details?) ..._rows(details).map(row),
              if (snapshot.connectionState != ConnectionState.done)
                const Center(child: CircularProgressIndicator())
              else if (snapshot.error case final error?) ...[
                Text(switch (error) {
                  // What a phone app from before this panel answers.
                  FriendlyException(message: 'Not found.') =>
                    'Update localflies on the phone to see more.',
                  _ => explain(error),
                }),
                TextButton(
                  onPressed: () => setState(() => _details = _load()),
                  child: const Text('Try again'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
