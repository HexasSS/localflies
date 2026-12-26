import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'browser.dart';
import 'pc_state.dart';
import 'thumbnail.dart';

/// The phone's albums: every folder with photos or videos.
class AlbumsView extends StatefulWidget {
  const AlbumsView({
    super.key,
    required this.state,
    required this.kind,
    required this.onOpen,
  });

  final PcState state;
  final MediaKind kind;
  final void Function(Album) onOpen;

  @override
  State<AlbumsView> createState() => _AlbumsViewState();
}

class _AlbumsViewState extends State<AlbumsView> {
  List<Album>? _albums;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    widget.state.changes.addListener(_refresh);
    _load();
  }

  @override
  void dispose() {
    widget.state.changes.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() => _load(keep: true);

  Future<void> _load({bool keep = false}) async {
    final request = ++_request;
    setState(() {
      if (!keep) _albums = null;
      _error = null;
    });
    try {
      final albums = await widget.state.ask(
        (client) => client.albums(widget.kind),
      );
      if (mounted && request == _request) setState(() => _albums = albums);
    } catch (error) {
      if (mounted && request == _request) {
        setState(() => _error = explain(error));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final albums = _albums;
    if (_error != null || (albums?.isEmpty ?? false)) {
      return LoadError(
        message: _error ?? 'There are no albums to show.',
        onRetry: _load,
      );
    }
    if (albums == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final text = Theme.of(context).textTheme;
    return GridView.builder(
      padding: const EdgeInsets.all(20),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 210,
        mainAxisExtent: 250,
        mainAxisSpacing: 16,
        crossAxisSpacing: 16,
      ),
      itemCount: albums.length,
      itemBuilder: (context, index) {
        final album = albums[index];
        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => widget.onOpen(album),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox.expand(
                    child: ColoredBox(
                      color: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                      child: Thumbnail(state: widget.state, entry: album.cover),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                album.name,
                style: text.titleSmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text('${album.count}', style: text.bodySmall),
              const SizedBox(height: 4),
            ],
          ),
        );
      },
    );
  }
}
