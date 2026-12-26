import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../core/connection_retry.dart';
import '../core/models.dart';
import 'actions.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'pc_state.dart';
import 'phone_scan.dart';

/// Copies the selected files here, and moves each one to the phone's trash once
/// its copy is proven identical.
Future<void> copyThenDelete(
  BuildContext context,
  PcState state,
  Selection selection,
) async {
  if (state.copier != null) return;
  final files = selection.items;
  final confirmed = await confirm(
    context,
    title: 'Move ${countOf(files.length, 'file')} to this computer?',
    message:
        'Each copy is compared with the file on your phone. Only when they are '
        'identical does the file go to the trash on your phone, where it keeps '
        'using space until you delete it from the trash.'
        '${whatsAppWarning(files)}',
    action: 'Choose a folder',
  );
  if (!confirmed) return;
  final folder = await getDirectoryPath(confirmButtonText: 'Copy here');
  if (folder == null || !context.mounted || state.copier != null) return;
  final messenger = ScaffoldMessenger.of(context);
  void say(String message) =>
      messenger.showSnackBar(SnackBar(content: Text(message)));

  Clash? forAll;
  try {
    final (copied, trashed) = await state.copyThenTrash(files, folder, (
      path,
    ) async {
      if (forAll case final answer?) return answer;
      if (!context.mounted) return Clash.skip;
      final (answer, all) = await askClash(
        context,
        name: p.basename(path),
        question: 'What should happen to the file on this computer?',
      );
      if (all) forAll = answer;
      return answer;
    });
    selection.clear();
    final moved = trashed.where((result) => result.isDone).length;
    final problems = [
      ...copied.failed,
      for (final result in trashed)
        if (!result.isDone)
          '${p.posix.basename(result.path)}: copied, but still on the phone. '
              '${result.error}',
    ];
    say(
      [
        'Moved ${countOf(moved, 'file')} to this computer',
        if (copied.skipped > 0) '${copied.skipped} skipped',
        if (problems.isNotEmpty) '${problems.length} still on the phone',
      ].join(', '),
    );
    if (problems.isNotEmpty && context.mounted) {
      await showFailures(
        context,
        'Some files are still on the phone',
        problems,
      );
    }
  } on CopyCancelled {
    say('Cancelled. Nothing was deleted from the phone.');
  } catch (error) {
    say(explainOlderPhone(error));
  }
}
