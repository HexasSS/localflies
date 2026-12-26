import 'models.dart';
import 'storage_scan.dart';

/// Files that are worth a look when the phone is full. They are only ever
/// shown. The person picks what goes, and it goes to the trash.
enum CleanGroup { large, screenshots, downloads, installers, whatsapp }

/// What counts as large and as old.
class CleanFilter {
  const CleanFilter({this.megabytes = 100, this.days = 30});

  factory CleanFilter.fromQuery(Map<String, String> query) => CleanFilter(
    // Smaller files are not kept by the scan.
    megabytes: int.parse(query['megabytes'] ?? '100')
        .clamp(smallestMegabytes, 1 << 20),
    days: int.parse(query['days'] ?? '30').clamp(0, 36500),
  );

  static const smallestMegabytes = 50;

  /// Large files have at least this size.
  final int megabytes;

  /// Screenshots and downloads have not changed for this long.
  final int days;

  bool matches(CleanGroup group, RemoteEntry file, DateTime now) =>
      switch (group) {
        CleanGroup.large => file.size >= megabytes * 1000000,
        CleanGroup.screenshots || CleanGroup.downloads =>
          file.modified?.isBefore(now.subtract(Duration(days: days))) ?? false,
        CleanGroup.installers || CleanGroup.whatsapp => true,
      };

  Map<String, String> toQuery() => {'megabytes': '$megabytes', 'days': '$days'};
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

final _screenshot = RegExp(r'screen[ _-]?(shot|record)', caseSensitive: false);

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

/// Chats and their backups live next to WhatsApp's media. Losing those cannot
/// be made good, so they are never suggested, however large they are.
bool isPrivateToWhatsApp(List<String> folders) =>
    isWhatsApp(folders) && !_whatsappMedia.hasMatch(folders.join('/'));

/// The groups a scanned file belongs to, before any [CleanFilter].
Set<CleanGroup> cleanGroupsOf(RemoteEntry file, FileKind kind) {
  final folders = foldersOf(file.path);
  if (isPrivateToWhatsApp(folders)) return const {};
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
