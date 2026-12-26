import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'actions.dart';
import 'albums_view.dart';
import 'browser.dart';
import 'drag_drop.dart';
import 'details_panel.dart';
import 'entry_tile.dart';
import 'pc_state.dart';
import 'thumbnail.dart';
import 'video_view.dart';
import 'zoom.dart';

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
  bool _byAlbum = false;

  /// The album that is open, if any.
  Album? _album;
  bool _oldestFirst = false;

  /// The day the person jumped to, if any.
  DateTime? _day;

  MediaFilter get _filter => MediaFilter(
    kind: _kind,
    album: _album?.id,
    oldestFirst: _oldestFirst,
    // Newest first starts at the end of the chosen day.
    from: switch (_day) {
      null => null,
      final day when _oldestFirst => day,
      final day => DateTime(day.year, day.month, day.day + 1),
    },
  );

  /// Changes with every reload, so late answers for an old filter are ignored.
  int _generation = 0;
  int _offset = 0;
  bool _loading = false;
  bool _complete = false;
  String? _error;

  /// Why nothing shows although the phone lists files here.
  String? _missing;

  /// A reload after a change failed, so what is shown is from before it.
  bool _stale = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_fillWindow);
    widget.state.changes.addListener(_refresh);
    _loadMore();
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_refresh);
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    // First, because scrolling can start a load that must count as old.
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _generation++;
    _loading = false;
    _stale = false;
    _days.clear();
    _missing = null;
    _seen.clear();
    _offset = 0;
    _complete = false;
    await _loadMore();
  }

  /// Loads what is shown again after a change. The old grid stays until the new
  /// one is complete, so the scroll position does too.
  Future<void> _refresh() async {
    final generation = ++_generation;
    final filter = _filter;
    final wanted = _offset > _pageSize ? _offset : _pageSize;
    _loading = true;
    final entries = <RemoteEntry>[];
    var complete = false;
    try {
      while (!complete && (entries.length < wanted || !entries.any(_isThere))) {
        final page = await widget.state.ask(
          (client) =>
              client.media(filter, offset: entries.length, limit: _pageSize),
        );
        if (!mounted || generation != _generation) return;
        entries.addAll(page);
        complete = page.length < _pageSize;
      }
    } catch (problem) {
      if (!mounted || generation != _generation) return;
      // The old photos stay, so the person does not lose their place.
      final message = explain(problem);
      setState(() {
        _error = message;
        _stale = true;
        _loading = false;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      return;
    }
    setState(() {
      _days.clear();
      _missing = null;
      _seen.clear();
      _offset = entries.length;
      _complete = complete;
      _error = null;
      _stale = false;
      _loading = false;
      _add(entries);
    });
  }

  /// The phone's index can still list files that are gone, without a path.
  static bool _isThere(RemoteEntry entry) => entry.path.isNotEmpty;

  void _add(List<RemoteEntry> page) {
    final missing = page.where((entry) => !_isThere(entry));
    if (missing.isNotEmpty) {
      _missing = missing.any((entry) => entry.size > 0)
          ? 'These files are in a part of the phone that localflies cannot '
                'reach.'
          : "The phone's photo list still has $_offset items here, but the "
                'files are gone.';
    }
    for (final entry in page) {
      // A new photo shifts the pages, so an entry can arrive twice.
      if (!_isThere(entry) || !_seen.add(entry.path)) continue;
      final taken = entry.taken ?? entry.modified ?? DateTime(1970);
      final day = DateTime(taken.year, taken.month, taken.day);
      (_days[day] ??= []).add(entry);
    }
  }

  Future<void> _loadMore() async {
    if (_loading || _complete) return;
    final generation = _generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      List<RemoteEntry> page;
      do {
        page = await widget.state.ask(
          (client) => client.media(_filter, offset: _offset, limit: _pageSize),
        );
        if (!mounted || generation != _generation) return;
        _offset += page.length;
        _complete = page.length < _pageSize;
        _add(page);
        // A page with nothing to show would look like the end.
      } while (!_complete && !page.any(_isThere));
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

  void _show({MediaKind? kind, bool? byAlbum, Album? album}) {
    widget.selection.clear();
    setState(() {
      if (byAlbum != null || album?.id != _album?.id) _day = null;
      _kind = kind ?? _kind;
      _byAlbum = byAlbum ?? _byAlbum;
      _album = album;
    });
    if (!_byAlbum || album != null) _reload();
  }

  void _sort(bool oldestFirst) {
    setState(() => _oldestFirst = oldestFirst);
    _reload();
  }

  Future<void> _pickDay() async {
    final day = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime(1990),
      lastDate: DateTime.now(),
      helpText: 'Go to date',
    );
    if (day == null || !mounted) return;
    setState(() => _day = day);
    _reload();
  }

  static String _dayName(DateTime day) =>
      '${day.day} ${_months[day.month - 1]} ${day.year}';

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        child: Wrap(
          spacing: 16,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: false, label: Text('By date')),
                ButtonSegment(value: true, label: Text('Albums')),
              ],
              selected: {_byAlbum},
              onSelectionChanged: (values) => _show(byAlbum: values.single),
            ),
            SegmentedButton<MediaKind>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: MediaKind.all, label: Text('All')),
                ButtonSegment(value: MediaKind.photos, label: Text('Photos')),
                ButtonSegment(value: MediaKind.videos, label: Text('Videos')),
              ],
              selected: {_kind},
              onSelectionChanged: (kinds) =>
                  _show(kind: kinds.single, album: _album),
            ),
            if (!_byAlbum || _album != null) ...[
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, label: Text('Newest first')),
                  ButtonSegment(value: true, label: Text('Oldest first')),
                ],
                selected: {_oldestFirst},
                onSelectionChanged: (values) => _sort(values.single),
              ),
              if (_day case final day?)
                InputChip(
                  label: Text('From ${_dayName(day)}'),
                  onPressed: _pickDay,
                  deleteButtonTooltipMessage: 'Show all dates',
                  onDeleted: () {
                    setState(() => _day = null);
                    _reload();
                  },
                )
              else
                TextButton.icon(
                  onPressed: _pickDay,
                  icon: const Icon(Icons.calendar_month),
                  label: const Text('Go to date'),
                ),
            ],
          ],
        ),
      ),
      if (_album case final album?)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 20, 0),
          child: Row(
            children: [
              IconButton(
                tooltip: 'All albums',
                onPressed: _show,
                icon: const Icon(Icons.arrow_back),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  album.name,
                  style: Theme.of(context).textTheme.titleLarge,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      Expanded(
        child: _byAlbum && _album == null
            ? AlbumsView(
                key: ValueKey(_kind),
                state: widget.state,
                kind: _kind,
                onOpen: (album) => _show(album: album),
              )
            : _grid(context),
      ),
    ],
  );

  Widget _grid(BuildContext context) {
    if (_days.isEmpty) {
      if (_loading) return const Center(child: CircularProgressIndicator());
      return LoadError(
        message:
            _error ??
            _missing ??
            switch (_kind) {
              MediaKind.all => 'There are no photos or videos here.',
              MediaKind.photos => 'There are no photos here.',
              MediaKind.videos => 'There are no videos here.',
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
                  _dayName(day),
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
                itemBuilder: (context, index) => DragOut(
                  state: widget.state,
                  selection: widget.selection,
                  entry: entries[index],
                  child: PhotoTile(
                    state: widget.state,
                    selection: widget.selection,
                    entry: entries[index],
                    onOpen: () => showViewer(
                      context,
                      widget.state,
                      widget.selection,
                      all,
                      all.indexOf(entries[index]),
                    ),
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
                    ? LoadError(
                        message: _error!,
                        onRetry: _stale ? _refresh : _loadMore,
                      )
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

/// A photo or video that can be opened and selected.
class PhotoTile extends StatelessWidget {
  const PhotoTile({
    super.key,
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
  Selection selection,
  List<RemoteEntry> entries,
  int index, {
  ValueListenable<Set<String>>? backedUp,
}) => Navigator.push(
  context,
  MaterialPageRoute<void>(
    builder: (_) => _Viewer(
      state: state,
      selection: selection,
      entries: entries,
      start: index,
      backedUp: backedUp,
    ),
  ),
);

class _Viewer extends StatefulWidget {
  const _Viewer({
    required this.state,
    required this.selection,
    required this.entries,
    required this.start,
    this.backedUp,
  });

  final PcState state;

  /// What is ticked in the page below.
  final Selection selection;
  final List<RemoteEntry> entries;
  final int start;

  /// The paths of files that are in the photo backup. It can change while a
  /// file is open. Null where the page below does not tell.
  final ValueListenable<Set<String>>? backedUp;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  late final _entries = [...widget.entries];
  late int _index = widget.start;

  /// The zoom of the open file. Every file opens showing all of it.
  var _zoom = ZoomController();
  String? _zoomed;

  /// Whether the details of the open file show beside it.
  bool _details = false;

  void _toggleDetails() => setState(() => _details = !_details);

  void _move(int step) =>
      setState(() => _index = (_index + step).clamp(0, _entries.length - 1));

  /// The actions of the grids, for the one file that is open.
  Selection get _open => Selection()..toggle(_entries[_index]);

  Future<void> _moveToFolder() async {
    final moved = await moveSelected(context, widget.state, _open);
    // Where something moved to, a file that was replaced may still be listed.
    _remove([
      for (final result in moved) ...[result.path, ?result.newPath],
    ]);
  }

  Future<void> _trash() async =>
      _remove(await trashSelected(context, widget.state, _open));

  /// Goes on to the next file when this one has left, and closes after the last.
  void _remove(List<String> paths) {
    if (paths.isEmpty) return;
    widget.selection.drop(paths);
    if (!mounted) return;
    final gone = {for (final path in paths) path.toLowerCase()};
    bool isGone(RemoteEntry entry) => gone.contains(entry.path.toLowerCase());
    if (_entries.every(isGone)) return Navigator.pop(context);
    final before = _entries.take(_index).where(isGone).length;
    setState(() {
      _entries.removeWhere(isGone);
      _index = (_index - before).clamp(0, _entries.length - 1);
    });
  }

  Future<void> _rename() async {
    final old = _entries[_index];
    final path = await renameSelected(context, widget.state, _open);
    if (path == null) return;
    widget.selection.drop([old.path]);
    if (!mounted) return;
    final index = _entries.indexOf(old);
    if (index >= 0) setState(() => _entries[index] = old.at(path));
  }

  List<Widget> _actions() {
    // As in the grids, nothing is changed while a copy runs.
    final busy = widget.state.copier != null;
    Widget button(String tooltip, IconData icon, VoidCallback onPressed) =>
        IconButton(
          tooltip: tooltip,
          onPressed: busy ? null : onPressed,
          icon: Icon(icon),
        );
    return [
      button(
        'Copy to this computer',
        Icons.download,
        () => copyToComputer(context, widget.state, _open),
      ),
      button('Move', Icons.drive_file_move_outlined, _moveToFolder),
      button('Rename', Icons.edit_outlined, _rename),
      button('Delete', Icons.delete_outline, _trash),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final entry = _entries[_index];
    if (_zoomed != entry.path) {
      _zoomed = entry.path;
      _zoom = ZoomController();
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _move(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _move(1),
        const SingleActivator(LogicalKeyboardKey.delete): () {
          if (widget.state.copier == null) _trash();
        },
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.pop(context),
        // Here, so that it still works after a click in the details.
        const SingleActivator(LogicalKeyboardKey.space): () {
          if (GlobalObjectKey(_zoom).currentState case final VideoViewState v) {
            v.playOrPause();
          }
        },
        const CharacterActivator('+'): () => _zoom.zoomIn(),
        const CharacterActivator('='): () => _zoom.zoomIn(),
        const CharacterActivator('-'): () => _zoom.zoomOut(),
        const CharacterActivator('0'): () => _zoom.reset(),
        const CharacterActivator('i'): _toggleDetails,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(entry.name),
                Row(
                  children: [
                    Text(
                      '${_index + 1} of ${_entries.length}, '
                      '${formatSize(entry.size)}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (widget.backedUp case final backedUp?)
                      ValueListenableBuilder(
                        valueListenable: backedUp,
                        builder: (_, paths, _) => paths.contains(entry.path)
                            ? const Padding(
                                padding: EdgeInsets.only(left: 12),
                                child: BackedUpMark(),
                              )
                            : const SizedBox.shrink(),
                      ),
                  ],
                ),
              ],
            ),
            actions: [
              // Without focus, so that Space stays with the video.
              ExcludeFocus(
                child: ListenableBuilder(
                  listenable: widget.state,
                  builder: (_, _) =>
                      Row(mainAxisSize: MainAxisSize.min, children: _actions()),
                ),
              ),
              ExcludeFocus(
                child: IconButton(
                  tooltip: _details ? 'Hide details' : 'Show details',
                  isSelected: _details,
                  onPressed: _toggleDetails,
                  icon: const Icon(Icons.info_outline),
                ),
              ),
              const SizedBox(height: 24, child: VerticalDivider(width: 24)),
              IconButton(
                tooltip: 'Previous',
                onPressed: _index == 0 ? null : () => _move(-1),
                icon: const Icon(Icons.chevron_left),
              ),
              IconButton(
                tooltip: 'Next',
                onPressed: _index == _entries.length - 1
                    ? null
                    : () => _move(1),
                icon: const Icon(Icons.chevron_right),
              ),
              const SizedBox(width: 8),
            ],
          ),
          // The bar of the page below is hidden by this one.
          bottomNavigationBar: ListenableBuilder(
            listenable: widget.state,
            builder: (_, _) => switch (widget.state.copier) {
              final copier? => CopyBar(copier: copier),
              null => const SizedBox.shrink(),
            },
          ),
          body: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: entry.isMovie
                    ? VideoView(
                        // New for every file, as the zoom is.
                        key: GlobalObjectKey(_zoom),
                        state: widget.state,
                        entry: entry,
                        zoom: _zoom,
                      )
                    : ZoomArea(
                        // A pinch must not carry on to the next photo.
                        key: ValueKey(entry.path),
                        zoom: _zoom,
                        doubleClick: true,
                        child: _Picture(
                          key: ValueKey(entry.path),
                          state: widget.state,
                          entry: entry,
                          zoom: _zoom,
                        ),
                      ),
              ),
              if (_details)
                SizedBox(
                  width: 300,
                  child: DetailsPanel(
                    key: ValueKey('${entry.path} ${entry.version}'),
                    state: widget.state,
                    entry: entry,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The open photo. Once zoomed into, a sharper preview is laid over the first.
class _Picture extends StatefulWidget {
  const _Picture({
    super.key,
    required this.state,
    required this.entry,
    required this.zoom,
  });

  final PcState state;
  final RemoteEntry entry;
  final ZoomController zoom;

  @override
  State<_Picture> createState() => _PictureState();
}

class _PictureState extends State<_Picture> {
  bool _sharp = false;

  @override
  void initState() {
    super.initState();
    widget.zoom.addListener(_zoomed);
  }

  @override
  void dispose() {
    widget.zoom.removeListener(_zoomed);
    super.dispose();
  }

  void _zoomed() {
    if (!_sharp && widget.zoom.scale > 1) setState(() => _sharp = true);
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Image(
        image: PhoneImage(widget.state, widget.entry, 2048),
        fit: BoxFit.contain,
        frameBuilder: (_, child, frame, _) => frame == null
            ? const Center(child: CircularProgressIndicator())
            : child,
        errorBuilder: (_, _, _) =>
            const Center(child: Text('This file has no preview.')),
      ),
      if (_sharp)
        Image(
          image: PhoneImage(widget.state, widget.entry, 4096),
          fit: BoxFit.contain,
          // The first preview stays if this one cannot be had.
          errorBuilder: (_, _, _) => const SizedBox.shrink(),
        ),
    ],
  );
}
