// The Windows app with nothing but an open folder dialog, for
// tool/check_windows_dialog.ps1.
import 'dart:async';

import 'package:localfiles/pc/computer_picker.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  runApp(const MaterialApp(home: Scaffold()));
  Timer(
    const Duration(seconds: 2),
    () => unawaited(pickComputerFolder(confirm: 'Copy here')),
  );
}
