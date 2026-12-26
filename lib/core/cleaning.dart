import 'models.dart';
import 'storage_scan.dart';

/// Files that are worth a look when the phone is full. They are only ever
/// shown. The person picks what goes, and it goes to the trash.
enum CleanGroup { large, screenshots, downloads, installers, whatsapp }

/// What counts as large and as old.
class CleanFilter {
  const CleanFilter({this.megabytes = 100, this.days = 30, this.otherDays = 0});

  factory CleanFilter.fromQuery(Map<String, String> query) => CleanFilter(
    // Smaller files are not kept by the scan.
    megabytes: int.parse(query['megabytes'] ?? '100')
        .clamp(smallestMegabytes, 1 << 20),
    days: int.parse(query['days'] ?? '30').clamp(0, 36500),
    otherDays: int.parse(query['otherDays'] ?? '0').clamp(0, 36500),
  );

  static const smallestMegabytes = 50;

  /// Large files have at least this size.
  final int megabytes;

  /// Screenshots and downloads have not changed for this long.
  final int days;

  /// The same for the other groups. Zero takes any age.
  final int otherDays;

  /// Whether the usual age of [group] is [days] and not [otherDays].
  static bool _isForOld(CleanGroup group) =>
      group == CleanGroup.screenshots || group == CleanGroup.downloads;

  int daysOf(CleanGroup group) => _isForOld(group) ? days : otherDays;

  /// The same filter with another age for [group] and those like it.
  CleanFilter withDays(CleanGroup group, int days) => CleanFilter(
    megabytes: megabytes,
    days: _isForOld(group) ? days : this.days,
    otherDays: _isForOld(group) ? otherDays : days,
  );

  bool matches(CleanGroup group, RemoteEntry file, DateTime now) {
    if (group == CleanGroup.large && file.size < megabytes * 1000000) {
      return false;
    }
    final days = daysOf(group);
    if (days == 0 && !_isForOld(group)) return true;
    return file.modified?.isBefore(now.subtract(Duration(days: days))) ?? false;
  }

  Map<String, String> toQuery() => {
    'megabytes': '$megabytes',
    'days': '$days',
    'otherDays': '$otherDays',
  };
}

/// The files of one group. [files] holds the largest of them, [total] counts
/// all of them.
class CleanList {
  const CleanList(this.files, this.total);

  factory CleanList.fromJson(Map<String, dynamic> json) => CleanList([
    for (final file in json['files'] as List)
      RemoteEntry.fromJson(file as Map<String, dynamic>),
  ], FolderTotal.fromJson(json['total'] as Map<String, dynamic>));

  /// How many files are sent at most.
  static const most = 1000;

  final List<RemoteEntry> files;
  final FolderTotal total;

  Map<String, dynamic> toJson() => {'files': files, 'total': total};
}

/// Also the names that Android's own recorder gives: screen-20261226-101500.mp4.
final _screenshot = RegExp(
  r'screen([ _-]?(shot|record)|-\d{8}-)',
  caseSensitive: false,
);

/// A copy of WhatsApp's chats, wherever the person put it.
final _chatBackup = RegExp(
  r'^msgstore|\.crypt\d*$|^chatstorage\.sqlite',
  caseSensitive: false,
);

/// WhatsApp's own folders now, and where older versions kept them.
final _whatsapp = RegExp(
  r'^(android/media/com\.whatsapp[^/]*|whatsapp|whatsapp business)(/|$)',
);
final _whatsappMedia = RegExp(
  r'^(android/media/com\.whatsapp[^/]*/)?whatsapp( business)?/media(/|$)',
);

/// The folders a shared path is in, in lower case because Android's storage
/// ignores case, and without the storage's name.
List<String> foldersOf(String path) {
  final parts = path.toLowerCase().split('/');
  return parts.sublist(1, parts.length - 1);
}

bool isWhatsApp(List<String> folders) => _whatsapp.hasMatch(folders.join('/'));

/// Deleting this may leave a gap in a chat.
bool isWhatsAppMedia(String path) => _whatsappMedia.hasMatch(
  path.substring(path.indexOf('/') + 1).toLowerCase(),
);

/// Files that are never suggested, however large they are.
///
/// Chats and their backups live next to WhatsApp's media, and may be copied
/// elsewhere. Losing those cannot be made good. Hidden files and folders are for apps:
/// without its ".nomedia" file, a folder that is meant to stay private shows up
/// in the gallery.
bool isOffLimits(RemoteEntry file) {
  final folders = foldersOf(file.path);
  return file.name.startsWith('.') ||
      folders.any((folder) => folder.startsWith('.')) ||
      _chatBackup.hasMatch(file.name) ||
      (isWhatsApp(folders) && !_whatsappMedia.hasMatch(folders.join('/')));
}

/// The groups a scanned file belongs to, before any [CleanFilter].
Set<CleanGroup> cleanGroupsOf(RemoteEntry file, FileKind kind) {
  if (isOffLimits(file)) return const {};
  final folders = foldersOf(file.path);
  final isPicture = kind == FileKind.photo || kind == FileKind.video;
  return {
    if (file.size >= CleanFilter.smallestMegabytes * 1000000) CleanGroup.large,
    if (isPicture && _screenshot.hasMatch('${folders.join('/')}/${file.name}'))
      CleanGroup.screenshots,
    if (kind == FileKind.app)
      CleanGroup.installers
    else if (folders.isNotEmpty &&
        (folders.first == 'download' || folders.first == 'downloads'))
      CleanGroup.downloads,
    if (isWhatsApp(folders)) CleanGroup.whatsapp,
  };
}
