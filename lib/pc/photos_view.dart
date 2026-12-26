import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'browser.dart';
import 'pc_state.dart';
import 'thumbnail.dart';

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July', //
  'August', 'September', 'October', 'November', 'December',
];

/// Photos and videos, newest first, grouped by day.
class PhotosView extends StatefulWidget {
  const PhotosView({super.key, required this.state, required this.selection});

  final PcState state;
  final Selection selection;

  @override
  State<PhotosView> createState() => _PhotosViewState();
}

class _PhotosViewState extends State<PhotosView> {
  static const _pageSize = 200;
  final _days = <DateTime, List<RemoteEntry>>{};
  final _seen = <String>{};
  final _scroll = ScrollController();
  MediaKind _kind = MediaKind.all;

  /// Changes with every reload, so late answers for an old filter are ignored.
  int _generation = 0;
  int _offset = 0;
  bool _loading = false;
  bool _complete = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_fillWindow);
    _loadMore();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    _generation++;
    _loading = false;
    _days.clear();
    _seen.clear();
    _offset = 0;
    _complete = false;
    await _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || _complete) return;
    final generation = _generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.state.ask(
        (client) =>
            client.media(kind: _kind, offset: _offset, limit: _pageSize),
      );
      if (!mounted || generation != _generation) return;
      _offset += page.length;
      _complete = page.length < _pageSize;
      for (final entry in page) {
        // A new photo shifts the pages, so an entry can arrive twice.
        if (entry.path.isEmpty || !_seen.add(entry.path)) continue;
        final taken = entry.taken ?? entry.modified ?? DateTime(1970);
        final day = DateTime(taken.year, taken.month, taken.day);
        (_days[day] ??= []).add(entry);
      }
    } catch (error) {
      if (generation == _generation) _error = explain(error);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
        // A large window can show a whole page without any scrolling.
        WidgetsBinding.instance.addPostFrameCallback((_) => _fillWindow());
      }
    }
  }

  void _fillWindow() {
    if (!mounted || _error != null || !_scroll.hasClients) return;
    if (_scroll.position.extentAfter < 1200) _loadMore();
  }

  void _filter(MediaKind kind) {
    widget.selection.clear();
    _kind = kind;
    _reload();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        child: SegmentedButton<MediaKind>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: MediaKind.all, label: Text('All')),
            ButtonSegment(value: MediaKind.photos, label: Text('Photos')),
            ButtonSegment(value: MediaKind.videos, label: Text('Videos')),
          ],
          selected: {_kind},
          onSelectionChanged: (kinds) => _filter(kinds.single),
        ),
      ),
      Expanded(child: _grid(context)),
    ],
  );

  Widget _grid(BuildContext context) {
    if (_days.isEmpty) {
      if (_loading) return const Center(child: CircularProgressIndicator());
      return LoadError(
        message:
            _error ??
            switch (_kind) {
              MediaKind.all => 'There are no photos or videos on the phone.',
              MediaKind.photos => 'There are no photos on the phone.',
              MediaKind.videos => 'There are no videos on the phone.',
            },
        onRetry: _reload,
      );
    }
    final all = [for (final day in _days.values) ...day];
    return NotificationListener<ScrollMetricsNotification>(
      // Making the window larger can reveal the end of the grid.
      onNotification: (_) {
        _fillWindow();
        return false;
      },
      child: CustomScrollView(
        controller: _scroll,
        slivers: [
          for (final MapEntry(key: day, value: entries) in _days.entries) ...[
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
              sliver: SliverToBoxAdapter(
                child: Text(
                  '${day.day} ${_months[day.month - 1]} ${day.year}',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              sliver: SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 170,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemCount: entries.length,
                itemBuilder: (context, index) => _PhotoTile(
                  state: widget.state,
                  selection: widget.selection,
                  entry: entries[index],
                  onOpen: () => showViewer(
                    context,
                    widget.state,
                    all,
                    all.indexOf(entries[index]),
                  ),
                ),
              ),
            ),
          ],
          SliverPadding(
            padding: const EdgeInsets.all(24),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: _error != null
                    ? LoadError(message: _error!, onRetry: _loadMore)
                    : _loading
                    ? const CircularProgressIndicator()
                    : TextButton.icon(
                        onPressed: _reload,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Refresh'),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PhotoTile extends StatelessWidget {
  const _PhotoTile({
    required this.state,
    required this.selection,
    required this.entry,
    required this.onOpen,
  });

  final PcState state;
  final Selection selection;
  final RemoteEntry entry;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: selection,
      child: Thumbnail(state: state, entry: entry),
      builder: (context, thumbnail) {
        final selected = selection.contains(entry);
        return Semantics(
          label: entry.name,
          selected: selected,
          button: true,
          child: Material(
            color: colors.surfaceContainerHighest,
            clipBehavior: Clip.antiAlias,
            borderRadius: BorderRadius.circular(4),
            child: Stack(
              fit: StackFit.expand,
              children: [
                thumbnail!,
                if (entry.isMovie)
                  const Center(
                    child: Icon(
                      Icons.play_circle,
                      color: Colors.white,
                      size: 36,
                      shadows: [Shadow(blurRadius: 6)],
                    ),
                  ),
                if (selected)
                  ColoredBox(color: colors.primary.withValues(alpha: 0.35)),
                Material(
                  type: MaterialType.transparency,
                  child: InkWell(onTap: onOpen),
                ),
                Align(
                  alignment: Alignment.topLeft,
                  child: IconButton(
                    tooltip: selected ? 'Deselect' : 'Select',
                    onPressed: () => selection.toggle(entry),
                    icon: Icon(
                      selected ? Icons.check_circle : Icons.circle_outlined,
                      color: Colors.white,
                      shadows: const [Shadow(blurRadius: 4)],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

Future<void> showViewer(
  BuildContext context,
  PcState state,
  List<RemoteEntry> entries,
  int index,
) => Navigator.push(
  context,
  MaterialPageRoute<void>(
    builder: (_) => _Viewer(state: state, entries: entries, start: index),
  ),
);

class _Viewer extends StatefulWidget {
  const _Viewer({
    required this.state,
    required this.entries,
    required this.start,
  });

  final PcState state;
  final List<RemoteEntry> entries;
  final int start;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late int _index = widget.start;

  void _move(int step) => setState(
    () => _index = (_index + step).clamp(0, widget.entries.length - 1),
  );

  @override
  Widget build(BuildContext context) {
    final entry = widget.entries[_index];
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _move(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _move(1),
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.pop(context),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(
            title: Text(entry.name),
            actions: [
              IconButton(
                tooltip: 'Previous',
                onPressed: _index == 0 ? null : () => _move(-1),
                icon: const Icon(Icons.chevron_left),
              ),
              IconButton(
                tooltip: 'Next',
                onPressed: _index == widget.entries.length - 1
                    ? null
                    : () => _move(1),
                icon: const Icon(Icons.chevron_right),
              ),
              const SizedBox(width: 8),
            ],
          ),
          body: Column(
            children: [
              Expanded(
                child: InteractiveViewer(
                  maxScale: 6,
                  child: SizedBox.expand(
                    child: Image(
                      key: ValueKey(entry.path),
                      image: PhoneImage(widget.state, entry, 2048),
                      fit: BoxFit.contain,
                      frameBuilder: (_, child, frame, _) => frame == null
                          ? const Center(child: CircularProgressIndicator())
                          : child,
                      errorBuilder: (_, _, _) => const Center(
                        child: Text('This file has no preview.'),
                      ),
                    ),
                  ),
                ),
              ),
              if (entry.isMovie)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Copy this video to the computer to play it.'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
