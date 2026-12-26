import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'shared_tree.dart';
import 'storage_scan.dart';

enum SearchOrder { newest, oldest, largest, name }

/// What to look for. Everything that is set has to match.
class SearchQuery {
  const SearchQuery({
    this.text = '',
    this.kind,
    this.minBytes,
    this.maxBytes,
    this.from,
    this.before,
    this.order = SearchOrder.newest,
  });

  factory SearchQuery.fromQuery(Map<String, String> query) {
    int? number(String key) =>
        query[key] == null ? null : int.parse(query[key]!);
    DateTime? date(String key) => switch (number(key)) {
      final int at => DateTime.fromMillisecondsSinceEpoch(at),
      _ => null,
    };
    T choice<T extends Enum>(List<T> values, String name) =>
        values.asNameMap()[name] ?? (throw const FormatException());
    return SearchQuery(
      text: query['text'] ?? '',
      kind: query['kind'] == null
          ? null
          : choice(FileKind.values, query['kind']!),
      minBytes: number('min'),
      maxBytes: number('max'),
      from: date('from'),
      before: date('before'),
      order: choice(SearchOrder.values, query['order'] ?? 'newest'),
    );
  }

  /// Words that all have to be in the name, in any order and any case.
  final String text;
  final FileKind? kind;

  /// Files of at least this size.
  final int? minBytes;

  /// Files smaller than this.
  final int? maxBytes;

  /// Changed at or after this moment.
  final DateTime? from;

  /// Changed before this moment.
  final DateTime? before;
  final SearchOrder order;

  List<String> get words => [
    for (final word in text.toLowerCase().split(RegExp(r'\s+')))
      if (word.isNotEmpty) word,
  ];

  /// Without any of these, every file on the phone would match.
  bool get isEmpty =>
      words.isEmpty &&
      kind == null &&
      minBytes == null &&
      maxBytes == null &&
      from == null &&
      before == null;

  /// Folders are only found by their name. They have no type, and their size
  /// and date say nothing about what is inside.
  bool get _wantsFolders =>
      words.isNotEmpty &&
      kind == null &&
      minBytes == null &&
      maxBytes == null &&
      from == null &&
      before == null;

  Map<String, String> toQuery() => {
    if (text.isNotEmpty) 'text': text,
    'kind': ?kind?.name,
    if (minBytes != null) 'min': '$minBytes',
    if (maxBytes != null) 'max': '$maxBytes',
    if (from != null) 'from': '${from!.millisecondsSinceEpoch}',
    if (before != null) 'before': '${before!.millisecondsSinceEpoch}',
    'order': order.name,
  };

  int compare(RemoteEntry a, RemoteEntry b) {
    final first = switch (order) {
      SearchOrder.newest => b.modified!.compareTo(a.modified!),
      SearchOrder.oldest => a.modified!.compareTo(b.modified!),
      SearchOrder.largest => b.size.compareTo(a.size),
      SearchOrder.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    };
    return first != 0 ? first : a.path.compareTo(b.path);
  }
}

/// The first matches in the order asked for, and how many there are in all.
class SearchResult {
  const SearchResult(this.entries, this.total);

  factory SearchResult.fromJson(Map<String, dynamic> json) => SearchResult([
    for (final entry in json['entries'] as List)
      RemoteEntry.fromJson(entry as Map<String, dynamic>),
  ], json['total'] as int);

  /// How many matches are sent at most.
  static const most = 1000;

  final List<RemoteEntry> entries;
  final int total;

  Map<String, dynamic> toJson() => {'entries': entries, 'total': total};
}

/// Looks through [roots] as they are now, without following links. It only
/// reads. Hidden items are left out, as in the Files view. Blocks, so run it in
/// an isolate.
SearchResult searchFiles(Map<String, String> roots, SearchQuery query) {
  final words = query.words;
  final found = <RemoteEntry>[];
  var total = 0;

  void keepFirst() {
    found.sort(query.compare);
    if (found.length > SearchResult.most) found.length = SearchResult.most;
  }

  // The name and type are known from the listing, so only files that pass
  // those are asked for their size and date.
  void look(FileSystemEntity item, String path, String name) {
    final isFolder = item is Directory;
    if (isFolder && !query._wantsFolders) return;
    final lower = name.toLowerCase();
    if (!words.every(lower.contains)) return;
    if (query.kind != null &&
        FileKind.of(RemoteEntry(path: path, isFolder: false)) != query.kind) {
      return;
    }
    final stat = item.statSync();
    // It may have been removed since the folder was listed.
    if (stat.type == FileSystemEntityType.notFound) return;
    final size = isFolder ? 0 : stat.size;
    if (query.minBytes case final min? when size < min) return;
    if (query.maxBytes case final max? when size >= max) return;
    if (query.from case final from? when stat.modified.isBefore(from)) return;
    if (query.before case final end? when !stat.modified.isBefore(end)) return;
    total++;
    found.add(
      RemoteEntry(
        path: path,
        isFolder: isFolder,
        size: size,
        modified: stat.modified,
      ),
    );
    if (found.length >= 2 * SearchResult.most) keepFirst();
  }

  void walk(Directory folder, String path) {
    final List<FileSystemEntity> items;
    try {
      items = folder.listSync(followLinks: false);
    } on FileSystemException {
      // Android keeps some folders closed.
      return;
    }
    for (final item in items) {
      if (item is! File && item is! Directory) continue;
      final name = p.basename(item.path);
      if (name.startsWith('.') || name.startsWith(ownPrefix)) continue;
      final itemPath = '$path/$name';
      look(item, itemPath, name);
      if (item is Directory) walk(item, itemPath);
    }
  }

  for (final MapEntry(key: name, value: root) in roots.entries) {
    walk(Directory(root), name);
  }
  keepFirst();
  return SearchResult(found, total);
}
