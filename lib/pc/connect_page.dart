import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/discovery.dart';
import '../core/models.dart';
import '../core/pc_client.dart';
import '../phone/phone_app.dart' show PairingCode;
import 'pc_state.dart';

/// Finds a phone and pairs with it.
class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key, required this.state});

  final PcState state;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  final _address = TextEditingController();
  List<FoundPhone> _phones = [];
  String? _error;
  bool _connecting = false;

  @override
  void initState() {
    super.initState();
    unawaited(_searchLoop());
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _searchLoop() async {
    while (mounted) {
      try {
        final phones = await widget.state.search();
        if (mounted) setState(() => _phones = phones);
      } on SocketException {
        // No network right now. Keep looking.
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }

  Future<void> _pair(String host, int port) async {
    if (_connecting) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    PairingAttempt? attempt;
    try {
      attempt = await PairingAttempt.start(
        host: host,
        port: port,
        pcName: Platform.localHostname,
      );
      if (!mounted) return attempt.cancel();
      final phone = await showDialog<PairedPhone>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _CodeDialog(attempt: attempt!),
      );
      if (phone != null) return await widget.state.usePhone(phone);
    } catch (error) {
      if (mounted) setState(() => _error = explain(error));
    } finally {
      attempt?.cancel();
      if (mounted) setState(() => _connecting = false);
    }
  }

  void _pairTyped() {
    final host = _address.text.trim();
    if (host.isNotEmpty) unawaited(_pair(host, defaultPort));
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Connect your phone', style: text.headlineMedium),
                const SizedBox(height: 16),
                const Text(
                  '1. Open localfiles on the phone and turn on sharing.\n'
                  '2. Tap "Pair a computer".\n'
                  '3. Choose the phone below.',
                ),
                const SizedBox(height: 24),
                if (_phones.isEmpty)
                  const ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(strokeWidth: 3),
                    ),
                    title: Text('Looking for phones on this network'),
                  ),
                for (final phone in _phones)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.smartphone),
                      title: Text(phone.name),
                      subtitle: Text(phone.host),
                      trailing: const Icon(Icons.chevron_right),
                      enabled: !_connecting,
                      onTap: () => _pair(phone.host, phone.port),
                    ),
                  ),
                const SizedBox(height: 24),
                Text('Phone not listed?', style: text.titleSmall),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _address,
                        decoration: const InputDecoration(
                          labelText: 'Address shown on the phone',
                          hintText: '192.168.1.20',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onSubmitted: (_) => _pairTyped(),
                      ),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.tonal(
                      onPressed: _connecting ? null : _pairTyped,
                      child: const Text('Connect'),
                    ),
                  ],
                ),
                if (_error case final error?) ...[
                  const SizedBox(height: 16),
                  Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CodeDialog extends StatefulWidget {
  const _CodeDialog({required this.attempt});

  final PairingAttempt attempt;

  @override
  State<_CodeDialog> createState() => _CodeDialogState();
}

class _CodeDialogState extends State<_CodeDialog> {
  bool _confirmed = false;
  String? _error;

  /// The phone is trusted only after the person confirms here as well, so an
  /// impostor cannot simply claim that the phone accepted.
  Future<void> _confirm() async {
    setState(() => _confirmed = true);
    try {
      final phone = await widget.attempt.accepted;
      if (mounted) Navigator.pop(context, phone);
    } catch (error) {
      if (mounted) setState(() => _error = explain(error));
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Does the phone show this code?'),
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          PairingCode(widget.attempt.code),
          const SizedBox(height: 16),
          Text(
            _error ??
                (_confirmed
                    ? 'Now tap "Same code" on the phone.'
                    : 'Only continue if both codes are the same.'),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(_error == null ? 'Cancel' : 'Close'),
      ),
      if (_error == null)
        FilledButton(
          onPressed: _confirmed ? null : _confirm,
          child: const Text('Same code'),
        ),
    ],
  );
}
