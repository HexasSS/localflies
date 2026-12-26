const protocolVersion = 1;
const defaultPort = 45655;
const discoveryPort = 45654;

/// A file or folder on the phone. [path] is relative to the shared roots and
/// always uses forward slashes, for example `Internal storage/DCIM/a.jpg`.
class RemoteEntry {
  const RemoteEntry({
    required this.path,
    required this.isFolder,
    this.size = 0,
    this.modified,
    this.taken,
    this.isVideo = false,
  });

  factory RemoteEntry.fromJson(Map<String, dynamic> json) => RemoteEntry(
    path: json['path'] as String,
    isFolder: json['folder'] as bool? ?? false,
    size: json['size'] as int? ?? 0,
    modified: _date(json['modified']),
    taken: _date(json['taken']),
    isVideo: json['video'] as bool? ?? false,
  );

  static DateTime? _date(Object? value) =>
      value is int ? DateTime.fromMillisecondsSinceEpoch(value) : null;

  final String path;
  final bool isFolder;
  final int size;
  final DateTime? modified;

  /// When a photo or video was taken. Only set in the photo grid.
  final DateTime? taken;
  final bool isVideo;

  String get name => path.split('/').last;

  bool get isPicture => const {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
    'avif',
    'dng', //
  }.contains(_extension);

  bool get isMovie =>
      isVideo ||
      const {'mp4', 'mkv', 'webm', 'mov', '3gp', 'avi'}.contains(_extension);

  String get _extension =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';

  Map<String, dynamic> toJson() => {
    'path': path,
    'folder': isFolder,
    'size': size,
    if (modified != null) 'modified': modified!.millisecondsSinceEpoch,
    if (taken != null) 'taken': taken!.millisecondsSinceEpoch,
    if (isVideo) 'video': true,
  };
}

enum MediaKind { all, photos, videos }

/// The phone could not be reached, or something else answered in its place.
/// Trying again, possibly at a new address, can help.
class ConnectionLostException extends FriendlyException {
  const ConnectionLostException(super.message);
}

/// An error whose message can be shown to the person as it is.
class FriendlyException implements Exception {
  const FriendlyException(this.message, {this.status});

  final String message;
  final int? status;

  @override
  String toString() => message;
}
