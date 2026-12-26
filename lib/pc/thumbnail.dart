import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'pc_state.dart';

/// Loads a preview from the phone and lets Flutter's image cache keep it.
@immutable
class PhoneImage extends ImageProvider<PhoneImage> {
  const PhoneImage(this.state, this.entry, this.size);

  final PcState state;
  final RemoteEntry entry;
  final int size;

  @override
  Future<PhoneImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(PhoneImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = await state.ask(
        (client) => client.thumbnail(entry.path, size),
      );
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (_) {
      // Do not cache the failure, so scrolling back tries again.
      PaintingBinding.instance.imageCache.evict(this);
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PhoneImage &&
      other.entry.path == entry.path &&
      other.entry.modified == entry.modified &&
      other.size == size;

  @override
  int get hashCode => Object.hash(entry.path, entry.modified, size);
}

class Thumbnail extends StatelessWidget {
  const Thumbnail({super.key, required this.state, required this.entry});

  final PcState state;
  final RemoteEntry entry;

  @override
  Widget build(BuildContext context) => Image(
    image: PhoneImage(state, entry, 320),
    fit: BoxFit.cover,
    gaplessPlayback: true,
    errorBuilder: (_, _, _) => Center(
      child: Icon(entry.isMovie ? Icons.movie_outlined : Icons.image_outlined),
    ),
  );
}
