import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/pc_client.dart';
import '../core/storage_scan.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'pc_state.dart';

/// Like [explain], for requests that older phone apps do not know.
String explainOlderPhone(Object error) =>
    error is FriendlyException && error.status == 404
    ? 'The app on the phone is older than this one. Update it to use this page.'
    : explain(error);

/// The scan of the phone's storage, shared by the views that show its results.
class PhoneScan extends ChangeNotifier {
  PhoneScan(this._state) {
    refresh();
  }

  static const _pollEvery = Duration(milliseconds: 700);

  final PcState _state;
  Timer? _poll;
  bool _disposed = false;

  StorageStatus? status;
  String? error;

  Future<void> refresh() => _ask((client) => client.storageStatus());
  Future<void> start() => _ask((client) => client.scanStorage());
  Future<void> cancel() => _ask((client) => client.cancelStorageScan());

  Future<void> _ask(Future<StorageStatus> Function(PcClient) request) async {
    _poll?.cancel();
    try {
      final answer = await _state.ask(request);
      if (_disposed) return;
      status = answer;
      error = null;
      if (answer.state == ScanState.running) {
        _poll?.cancel();
        _poll = Timer(_pollEvery, refresh);
      }
    } catch (problem) {
      if (_disposed) return;
      error = explainOlderPhone(problem);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    super.dispose();
  }
}

/// Asks for a scan when there is none yet, and shows [builder] after that.
class ScanGate extends StatelessWidget {
  const ScanGate({
    super.key,
    required this.scan,
    required this.reason,
    required this.builder,
  });

  final PhoneScan scan;

  /// What a scan is good for here.
  final String reason;
  final Widget Function(BuildContext context, StorageStatus status) builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scan,
    builder: (context, _) {
      if (scan.error case final error?) {
        return LoadError(message: error, onRetry: scan.refresh);
      }
      final status = scan.status;
      if (status == null) {
        return const Center(child: CircularProgressIndicator());
      }
      return status.finished == null
          ? _firstScan(status)
          : builder(context, status);
    },
  );

  Widget _firstScan(StorageStatus status) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (status.state == ScanState.running) ...[
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(_progress(status)),
            const SizedBox(height: 16),
            TextButton(onPressed: scan.cancel, child: const Text('Cancel')),
          ] else ...[
            Text(
              status.state == ScanState.failed
                  ? 'The scan stopped before it was complete.'
                  : '$reason Scanning only reads, it changes nothing.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: scan.start,
              child: const Text('Scan the phone'),
            ),
          ],
        ],
      ),
    ),
  );
}

String _progress(StorageStatus status) =>
    'Scanning: ${countOf(status.files, 'file')}, ${formatSize(status.bytes)}';

/// When the results are from, and a way to renew them.
List<Widget> scanAge(PhoneScan scan, StorageStatus status) {
  if (status.state == ScanState.running) {
    return [
      const SizedBox.square(
        dimension: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      Text(_progress(status)),
      TextButton(onPressed: scan.cancel, child: const Text('Cancel')),
    ];
  }
  final at = status.finished!;
  String two(int value) => '$value'.padLeft(2, '0');
  return [
    Text(
      status.state == ScanState.failed
          ? 'The new scan failed. These are older results.'
          : 'Scanned ${at.year}-${two(at.month)}-${two(at.day)} '
                '${two(at.hour)}:${two(at.minute)}',
    ),
    TextButton.icon(
      onPressed: scan.start,
      icon: const Icon(Icons.refresh),
      label: const Text('Scan again'),
    ),
  ];
}
