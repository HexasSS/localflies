import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A small JSON file in the app's private folder. Writes go to a temporary
/// file first, so a crash cannot leave a half-written one.
class JsonStore {
  JsonStore(String folder, String name) : _file = File(p.join(folder, name));

  /// Another file in the same folder.
  JsonStore beside(String name) => JsonStore(_file.parent.path, name);

  final File _file;
  Future<void> _last = Future.value();

  Future<Map<String, dynamic>> read() async {
    if (!await _file.exists()) return {};
    try {
      return jsonDecode(await _file.readAsString()) as Map<String, dynamic>;
    } on FormatException {
      return {};
    }
  }

  Future<void> write(Map<String, dynamic> value) {
    final text = jsonEncode(value);
    return _last = _last.catchError((_) {}).then((_) async {
      await _file.parent.create(recursive: true);
      final temporary = File('${_file.path}.tmp');
      await temporary.writeAsString(text, flush: true);
      await temporary.rename(_file.path);
    });
  }
}
