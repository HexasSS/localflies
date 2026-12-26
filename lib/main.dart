import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'core/store.dart';
import 'pc/pc_app.dart';
import 'pc/pc_state.dart';
import 'pc/video_view.dart';
import 'pc/windows_settings.dart';
import 'phone/phone_app.dart';
import 'phone/phone_state.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final folder = (await getApplicationSupportDirectory()).path;
  final Widget home;
  if (Platform.isAndroid) {
    final state = PhoneState(JsonStore(folder, 'phone.json'));
    await state.load();
    home = PhoneHome(state: state);
  } else {
    // Early, so that it is usually done before the first video.
    unawaited(loadVideoLibrary());
    final windows = Platform.isWindows
        ? WindowsSettings(JsonStore(folder, 'windows.json'))
        : null;
    await windows?.load();
    final state = PcState(JsonStore(folder, 'pc.json'), windows: windows);
    await state.load();
    home = PcHome(state: state);
  }
  runApp(LocalFliesApp(home: home));
}

class LocalFliesApp extends StatelessWidget {
  const LocalFliesApp({super.key, required this.home});

  final Widget home;

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness brightness) => ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF146B5C),
        brightness: brightness,
      ),
    );
    return MaterialApp(
      title: 'localflies',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      home: home,
    );
  }
}
