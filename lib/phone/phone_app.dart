import 'package:material_ui/material_ui.dart';

import '../core/phone_server.dart';
import 'phone_state.dart';

class PhoneHome extends StatefulWidget {
  const PhoneHome({super.key, required this.state});

  final PhoneState state;

  @override
  State<PhoneHome> createState() => _PhoneHomeState();
}

class _PhoneHomeState extends State<PhoneHome> {
  late final AppLifecycleListener _lifecycle;

  PhoneState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: state.refreshPermissions);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: state,
    builder: (context, _) => Scaffold(
      appBar: AppBar(title: const Text('localfiles')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (state.pairing case final request?)
              _PairingCard(state: state, request: request)
            else if (!state.hasFileAccess)
              _AskCard(
                icon: Icons.folder_open,
                title: 'Allow access to your files',
                text:
                    'localfiles needs "All files access" to show your photos '
                    'and folders on your computer.',
                button: 'Open settings',
                onPressed: state.askFileAccess,
              )
            else ...[
              _sharingCard(context),
              if (state.isSharing) _pairCard(context),
              if (state.isSharing && !state.hasNotifications)
                _AskCard(
                  icon: Icons.notifications_off_outlined,
                  title: 'Show when sharing is on',
                  text:
                      'Allow notifications so you can always see that sharing '
                      'is on, and stop it from there.',
                  button: 'Open settings',
                  onPressed: state.askNotifications,
                ),
              if (state.isSharing && !state.isBatteryUnrestricted)
                _AskCard(
                  icon: Icons.battery_saver,
                  title: 'Keep sharing with the screen off',
                  text:
                      'Android may pause sharing to save battery. Allow '
                      'localfiles to run in the background. If sharing still '
                      'stops, also allow background use for localfiles in '
                      "your phone's own battery settings.",
                  button: 'Allow',
                  onPressed: state.askBattery,
                ),
            ],
            if (state.paired.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                'Paired computers',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              for (final pc in state.paired)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.computer),
                  title: Text(pc.name),
                  subtitle: Text(
                    'Paired ${pc.added.day}/${pc.added.month}/${pc.added.year}',
                  ),
                  trailing: IconButton(
                    tooltip: 'Remove ${pc.name}',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _confirmRemove(pc),
                  ),
                ),
            ],
          ],
        ),
      ),
    ),
  );

  Widget _sharingCard(BuildContext context) => Card(
    child: Column(
      children: [
        SwitchListTile(
          title: Text(state.isSharing ? 'Sharing is on' : 'Sharing is off'),
          subtitle: Text(
            state.error ??
                (state.isSharing
                    ? 'Paired computers on this Wi-Fi can see your files.'
                    : 'Turn on to browse this phone from your computer.'),
          ),
          value: state.isSharing,
          onChanged: state.isBusy
              ? null
              : (on) => on ? state.start() : state.stop(),
        ),
        if (state.isSharing && state.addresses.isNotEmpty)
          ListTile(
            title: const Text('Address'),
            subtitle: Text(
              '${state.addresses.join(' or ')}\n'
              'Type this on the computer if it does not find the phone.',
            ),
          ),
      ],
    ),
  );

  Widget _pairCard(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: state.isPairingOpen
        ? Card(
            child: ListTile(
              leading: const SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
              title: const Text('Waiting for your computer'),
              subtitle: const Text(
                'Open localfiles on the computer and choose this phone.',
              ),
              trailing: TextButton(
                onPressed: state.declinePairing,
                child: const Text('Cancel'),
              ),
            ),
          )
        : FilledButton.icon(
            onPressed: state.openPairing,
            icon: const Icon(Icons.add_link),
            label: const Text('Pair a computer'),
          ),
  );

  Future<void> _confirmRemove(PairedPc pc) async {
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${pc.name}?'),
        content: const Text('It will need to pair again to see your files.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (remove ?? false) state.removePc(pc);
  }
}

class _PairingCard extends StatelessWidget {
  const _PairingCard({required this.state, required this.request});

  final PhoneState state;
  final PairingRequest request;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Text(
            'Is this the code on ${request.pcName}?',
            style: Theme.of(context).textTheme.titleMedium,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          PairingCode(request.code!),
          const SizedBox(height: 16),
          const Text(
            'Only continue if both codes are the same. The computer will be '
            'able to see all your files.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: state.declinePairing,
                  child: const Text('Different'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: state.acceptPairing,
                  child: const Text('Same code'),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class PairingCode extends StatelessWidget {
  const PairingCode(this.code, {super.key});

  final String code;

  @override
  Widget build(BuildContext context) => Text(
    '${code.substring(0, 3)} ${code.substring(3)}',
    style: Theme.of(context).textTheme.displayMedium?.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
      fontWeight: FontWeight.w600,
    ),
  );
}

class _AskCard extends StatelessWidget {
  const _AskCard({
    required this.icon,
    required this.title,
    required this.text,
    required this.button,
    required this.onPressed,
  });

  final IconData icon;
  final String title;
  final String text;
  final String button;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon),
          const SizedBox(height: 8),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(text),
          const SizedBox(height: 12),
          FilledButton.tonal(onPressed: onPressed, child: Text(button)),
        ],
      ),
    ),
  );
}
