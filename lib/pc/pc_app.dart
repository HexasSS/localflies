import 'package:material_ui/material_ui.dart';

import 'browser.dart';
import 'connect_page.dart';
import 'pc_state.dart';

class PcHome extends StatelessWidget {
  const PcHome({super.key, required this.state});

  final PcState state;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: state,
    builder: (context, _) => state.client == null
        ? ConnectPage(state: state)
        : BrowserPage(
            key: ValueKey(state.client!.phone.fingerprint),
            state: state,
          ),
  );
}
