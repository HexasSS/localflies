import 'package:material_ui/material_ui.dart';

import '../core/copier.dart';
import '../core/models.dart';

/// What to do about one taken name, and whether that goes for the rest too.
/// Closing the dialog any other way means skip.
Future<(Clash, bool)> askClash(
  BuildContext context, {
  required String name,
  required String question,
}) async {
  var all = false;
  final answer = await showDialog<Clash>(
    context: context,
    barrierDismissible: false,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text('$name already exists'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(question),
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Do the same for the rest'),
              value: all,
              onChanged: (value) => setState(() => all = value ?? false),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, Clash.replace),
            child: const Text('Replace it'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, Clash.skip),
            child: const Text('Skip'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, Clash.keepBoth),
            child: const Text('Keep both'),
          ),
        ],
      ),
    ),
  );
  return (answer ?? Clash.skip, all);
}

/// True only when the person pressed [action]. With [isPermanent], Enter does
/// not confirm.
Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
  bool isPermanent = false,
}) async {
  final answer = await showDialog<bool>(
    context: context,
    builder: (context) {
      final colors = Theme.of(context).colorScheme;
      return AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            autofocus: isPermanent,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            autofocus: !isPermanent,
            style: isPermanent
                ? FilledButton.styleFrom(
                    backgroundColor: colors.error,
                    foregroundColor: colors.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      );
    },
  );
  return answer ?? false;
}

/// Asks for the name of a file or folder. Null when the person gave up.
Future<String?> askName(
  BuildContext context, {
  required String title,
  required String action,
  String initial = '',
  bool isFile = false,
  String? error,
}) => showDialog<String>(
  context: context,
  builder: (context) => _NameDialog(title, action, initial, isFile, error),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog(
    this.title,
    this.action,
    this.initial,
    this.isFile,
    this.error,
  );

  final String title;
  final String action;
  final String initial;
  final bool isFile;
  final String? error;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void initState() {
    super.initState();
    // Typing replaces the name and keeps the extension.
    final dot = widget.isFile ? widget.initial.lastIndexOf('.') : -1;
    _name.selection = TextSelection(
      baseOffset: 0,
      extentOffset: dot > 0 ? dot : widget.initial.length,
    );
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _done() {
    if (_name.text.trim().isEmpty) return;
    Navigator.pop(context, _name.text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 360,
      child: TextField(
        controller: _name,
        autofocus: true,
        decoration: InputDecoration(
          labelText: 'Name',
          errorText: widget.error,
          errorMaxLines: 3,
        ),
        onSubmitted: (_) => _done(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _done, child: Text(widget.action)),
    ],
  );
}

/// Blocks the window while [work] runs, so nothing is started twice.
Future<T> withProgress<T>(
  BuildContext context,
  String label,
  Future<T> Function() work,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 20),
            Text(label),
          ],
        ),
      ),
    ),
  );
  navigator.push(route);
  try {
    return await work();
  } finally {
    if (route.isActive) navigator.removeRoute(route);
  }
}

Future<void> showFailures(
  BuildContext context,
  String title,
  List<String> failures,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(child: Text(failures.join('\n'))),
    ),
    actions: [
      FilledButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Close'),
      ),
    ],
  ),
);

String countOf(int count, String thing) =>
    '$count $thing${count == 1 ? '' : 's'}';

String copySummary(CopyProgress result) => [
  'Copied ${countOf(result.filesDone - result.skipped, 'file')}',
  if (result.skipped > 0) '${result.skipped} skipped',
  if (result.failed.isNotEmpty) '${result.failed.length} failed',
].join(', ');
