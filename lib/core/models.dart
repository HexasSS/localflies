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

  /// The same file under another path.
  RemoteEntry at(String path) => RemoteEntry(
    path: path,
    isFolder: isFolder,
    size: size,
    modified: modified,
    taken: taken,
    isVideo: isVideo,
  );

  /// Changes whenever the file's content does, as far as size and date tell.
  String get version => '$size-${modified?.millisecondsSinceEpoch}';

  String get name => path.split('/').last;

  bool get isPicture =>
      !isFolder &&
      const {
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
      !isFolder &&
      (isVideo ||
          const {
            'mp4', 'mkv', 'webm', 'mov', '3gp', 'avi', //
          }.contains(_extension));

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

/// What a photo or video says about itself. Anything it does not say is null.
class FileDetails {
  const FileDetails({
    this.width,
    this.height,
    this.duration,
    this.taken,
    this.camera,
    this.aperture,
    this.exposure,
    this.iso,
    this.focalLength,
    this.latitude,
    this.longitude,
  });

  factory FileDetails.fromJson(Map<String, dynamic> json) => FileDetails(
    width: json['width'] as int?,
    height: json['height'] as int?,
    duration: switch (json['duration']) {
      final int milliseconds => Duration(milliseconds: milliseconds),
      _ => null,
    },
    taken: switch (json['taken']) {
      final int time => DateTime.fromMillisecondsSinceEpoch(time),
      // The camera's own clock, with no time zone. Read as UTC, so that no
      // zone of this computer shifts what it says.
      final String clock => DateTime.tryParse('${clock}Z'),
      _ => null,
    },
    camera: json['camera'] as String?,
    aperture: (json['aperture'] as num?)?.toDouble(),
    exposure: (json['exposure'] as num?)?.toDouble(),
    iso: json['iso'] as int?,
    focalLength: (json['focalLength'] as num?)?.toDouble(),
    latitude: (json['latitude'] as num?)?.toDouble(),
    longitude: (json['longitude'] as num?)?.toDouble(),
  );

  /// In pixels, the way the file is shown, so after turning it upright.
  final int? width;
  final int? height;
  final Duration? duration;

  /// For a photo the camera's clock, to be shown as it is.
  final DateTime? taken;
  final String? camera;

  /// The f-number.
  final double? aperture;

  /// In seconds.
  final double? exposure;
  final int? iso;

  /// In millimetres.
  final double? focalLength;
  final double? latitude;
  final double? longitude;
}

enum MediaKind { all, photos, videos }

/// Which photos and videos to show, and in which order.
class MediaFilter {
  const MediaFilter({
    this.kind = MediaKind.all,
    this.album,
    this.oldestFirst = false,
    this.from,
  });

  factory MediaFilter.fromQuery(Map<String, String> query) => MediaFilter(
    kind:
        MediaKind.values.asNameMap()[query['kind'] ?? 'all'] ??
        (throw const FormatException()),
    album: query['album'],
    oldestFirst: query['order'] == 'oldest',
    from: query['from'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(int.parse(query['from']!)),
  );

  final MediaKind kind;

  /// An [Album.id].
  final String? album;
  final bool oldestFirst;

  /// Where to start. Newest first shows what was taken before this moment,
  /// oldest first shows what was taken at or after it.
  final DateTime? from;

  Map<String, String> toQuery() => {
    'kind': kind.name,
    'album': ?album,
    if (oldestFirst) 'order': 'oldest',
    if (from != null) 'from': '${from!.millisecondsSinceEpoch}',
  };
}

/// A folder that contains photos or videos.
class Album {
  const Album({
    required this.id,
    required this.name,
    required this.count,
    required this.cover,
  });

  factory Album.fromJson(Map<String, dynamic> json) => Album(
    id: json['id'] as String,
    name: json['name'] as String,
    count: json['count'] as int,
    cover: RemoteEntry.fromJson(json['cover'] as Map<String, dynamic>),
  );

  final String id;
  final String name;
  final int count;

  /// The newest photo or video in it.
  final RemoteEntry cover;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'count': count,
    'cover': cover,
  };
}

/// What to do when something with the same name is already there. Replacing on
/// the phone moves the old item to the trash.
enum Clash { ask, replace, keepBoth, skip }

/// What happened to one item of a change on the phone.
class ChangeResult {
  const ChangeResult(this.path, {this.newPath, this.clash = false, this.error});

  factory ChangeResult.fromJson(Map<String, dynamic> json) => ChangeResult(
    json['path'] as String,
    newPath: json['newPath'] as String?,
    clash: json['clash'] as bool? ?? false,
    error: json['error'] as String?,
  );

  final String path;
  final String? newPath;

  /// Nothing was changed, because the name is taken. Ask the person, then send
  /// the item again with [Clash.replace] or [Clash.keepBoth].
  final bool clash;
  final String? error;

  bool get isDone => !clash && error == null;

  Map<String, dynamic> toJson() => {
    'path': path,
    if (newPath != null) 'newPath': newPath,
    if (clash) 'clash': true,
    if (error != null) 'error': error,
  };
}

/// Something in the phone's trash.
class TrashedItem {
  const TrashedItem({
    required this.id,
    required this.original,
    required this.trashed,
    required this.entry,
    required this.fileCount,
  });

  factory TrashedItem.fromJson(Map<String, dynamic> json) => TrashedItem(
    id: json['id'] as String,
    original: json['original'] as String,
    trashed: DateTime.fromMillisecondsSinceEpoch(json['trashed'] as int),
    entry: RemoteEntry.fromJson(json['entry'] as Map<String, dynamic>),
    fileCount: json['files'] as int,
  );

  final String id;

  /// Where it was, and where restoring puts it.
  final String original;
  final DateTime trashed;

  /// Where it is now, for previews. The size includes everything in a folder.
  final RemoteEntry entry;
  final int fileCount;

  Map<String, dynamic> toJson() => {
    'id': id,
    'original': original,
    'trashed': trashed.millisecondsSinceEpoch,
    'entry': entry,
    'files': fileCount,
  };
}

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
