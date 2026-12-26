/// What the person can change on the phone. Each action asks what it needs,
/// sends the change once and says what happened. The views reload through
/// [PcState.changes].
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../core/cleaning.dart';
import '../core/connection_retry.dart';
import '../core/models.dart';
import 'browser.dart';
import 'dialogs.dart';
import 'folder_picker.dart';
import 'pc_state.dart';

String _name(String path) => path.split('/').last;

void _say(ScaffoldMessengerState messenger, String message) =>
    messenger.showSnackBar(SnackBar(content: Text(message)));

/// Copies what is selected into a folder of this computer that the person
/// picks, asking about taken names.
Future<void> copyToComputer(
  BuildContext context,
  PcState state,
  Selection selection,
) async {
  if (state.copier != null) return;
  final items = selection.items;
  final messenger = ScaffoldMessenger.of(context);
  // The viewer can be closed while the copy runs. Questions and failures must
  // still reach the person, so they are shown from the window itself.
  final window = Navigator.of(context, rootNavigator: true).context;
  final folder = await getDirectoryPath(confirmButtonText: 'Copy here');
  if (folder == null || !window.mounted || state.copier != null) return;
  Clash? forAll;
  String message;
  var showFolder = true;
  try {
    final result = await state.copy(items, folder, (path) async {
      if (forAll case final answer?) return answer;
      if (!window.mounted) return Clash.skip;
      final (answer, all) = await askClash(
        window,
        name: p.basename(path),
        question: 'What should happen to the file on this computer?',
      );
      if (all) forAll = answer;
      return answer;
    });
    selection.clear();
    message = copySummary(result);
    if (result.failed.isNotEmpty && window.mounted) {
      await showFailures(window, 'Some files were not copied', result.failed);
    }
  } on CopyCancelled {
    message = 'Copy cancelled. Files that were finished are kept.';
  } catch (error) {
    message = explain(error);
    showFolder = false;
  }
  messenger.showSnackBar(
    SnackBar(
      content: Text(message),
      // With an action it would stay, and hold back every later message.
      persist: false,
      action: showFolder
          ? SnackBarAction(
              label: 'Open folder',
              onPressed: () => openFolder(folder),
            )
          : null,
    ),
  );
}

/// Shows a folder of this computer in Explorer.
Future<void> openFolder(String folder) async {
  final command = Platform.isWindows ? 'explorer.exe' : 'xdg-open';
  await Process.start(command, [folder], mode: ProcessStartMode.detached);
}

/// What left its place.
Future<List<ChangeResult>> moveSelected(
  BuildContext context,
  PcState state,
  Selection selection,
) async {
  final items = selection.items;
  final folder = await pickFolder(
    context,
    state,
    title: 'Move ${_what(items)} to',
    action: 'Move here',
    // A folder cannot be moved into itself.
    hidden: {
      for (final item in items)
        if (item.isFolder) item.path,
    },
  );
  if (folder == null || !context.mounted) return const [];
  final messenger = ScaffoldMessenger.of(context);

  Future<List<ChangeResult>> send(List<String> paths, Clash clash) =>
      withProgress(
        context,
        'Moving',
        () =>
            state.change((client) => client.move(paths, folder, clash: clash)),
      );

  final results = <ChangeResult>[];
  var skipped = 0;
  String? problem;
  try {
    final first = await send([for (final item in items) item.path], Clash.ask);
    results.addAll(first.where((result) => !result.clash));

    // Names that this move has filled. Replacing one of those would put a
    // selected item in the trash, so the next one is numbered instead.
    final filled = {
      for (final result in first)
        if (result.isDone) _name(result.path).toLowerCase(),
    };
    final answers = <Clash, List<String>>{};
    Clash? forAll;
    for (final result in first.where((result) => result.clash)) {
      final name = _name(result.path);
      var answer = Clash.keepBoth;
      if (!filled.contains(name.toLowerCase())) {
        if (forAll != null) {
          answer = forAll;
        } else {
          if (!context.mounted) return _moved(results);
          final (chosen, all) = await askClash(
            context,
            name: name,
            question:
                'The folder you chose already has this name. Replacing moves '
                'the old one to the trash.',
          );
          answer = chosen;
          if (all) forAll = chosen;
        }
      }
      if (answer == Clash.skip) {
        skipped++;
        continue;
      }
      filled.add(name.toLowerCase());
      (answers[answer] ??= []).add(result.path);
    }
    for (final MapEntry(key: clash, value: paths) in answers.entries) {
      if (!context.mounted) return _moved(results);
      results.addAll(await send(paths, clash));
    }
  } catch (error) {
    // What the phone already answered is still reported.
    problem = explain(error);
  }
  selection.clear();
  if (!context.mounted) return _moved(results);
  if (problem != null && results.isEmpty) {
    _say(messenger, problem);
    return const [];
  }
  await reportChanges(
    context,
    messenger,
    results,
    'Moved',
    skipped: skipped,
    problem: problem,
  );
  return _moved(results);
}

List<ChangeResult> _moved(List<ChangeResult> results) => [
  for (final result in results)
    if (result.isDone && result.newPath != result.path) result,
];

/// The new path, or null when the item keeps its name.
Future<String?> renameSelected(
  BuildContext context,
  PcState state,
  Selection selection,
) async {
  final item = selection.items.single;
  final messenger = ScaffoldMessenger.of(context);
  var name = item.name;
  String? error;
  while (true) {
    if (!context.mounted) return null;
    final entered = await askName(
      context,
      title: 'Rename ${item.name}',
      action: 'Rename',
      initial: name,
      isFile: !item.isFolder,
      error: error,
    );
    if (entered == null || entered == item.name || !context.mounted) {
      return null;
    }
    name = entered;
    try {
      final result = await withProgress(
        context,
        'Renaming',
        () => state.change((client) => client.rename(item.path, name)),
      );
      if (result.clash) {
        error = 'Something with that name is already there.';
      } else if (result.error != null) {
        error = result.error;
      } else {
        selection.clear();
        final parent = item.path.substring(0, item.path.lastIndexOf('/') + 1);
        return result.newPath ?? '$parent$name';
      }
    } catch (problem) {
      selection.clear();
      _say(messenger, explain(problem));
      return null;
    }
  }
}

/// To end a question about deleting [items]. Empty without WhatsApp media.
String whatsAppWarning(List<RemoteEntry> items) =>
    items.any((item) => isWhatsAppMedia(item.path))
    ? '\n\nThis includes WhatsApp media, which may no longer open in your chats.'
    : '';

/// The items that went to the trash.
Future<List<String>> trashSelected(
  BuildContext context,
  PcState state,
  Selection selection,
) async {
  final items = selection.items;
  final confirmed = await confirm(
    context,
    title: 'Delete ${_what(items)}?',
    message:
        'What you delete goes to the trash on your phone, where you can '
        'restore it. It keeps using space until you delete it from the trash.'
        '${whatsAppWarning(items)}',
    action: 'Move to trash',
  );
  if (!confirmed || !context.mounted) return const [];
  final messenger = ScaffoldMessenger.of(context);
  try {
    final results = await withProgress(
      context,
      'Moving to trash',
      () => state.change(
        (client) => client.trash(
          [for (final item in items) item.path],
          // A file that changed since it was shown here is kept.
          versions: {
            for (final item in items)
              if (!item.isFolder) item.path: item.version,
          },
        ),
      ),
    );
    selection.clear();
    if (context.mounted) {
      await reportChanges(context, messenger, results, 'Moved to trash:');
    }
    return [
      for (final result in results)
        if (result.isDone) result.path,
    ];
  } catch (error) {
    selection.clear();
    _say(messenger, explain(error));
    return const [];
  }
}

Future<void> newFolder(
  BuildContext context,
  PcState state,
  String parent,
) async {
  final messenger = ScaffoldMessenger.of(context);
  var name = '';
  String? error;
  while (true) {
    if (!context.mounted) return;
    final entered = await askName(
      context,
      title: 'New folder',
      action: 'Create',
      initial: name,
      error: error,
    );
    if (entered == null || !context.mounted) return;
    name = entered;
    try {
      await withProgress(
        context,
        'Creating folder',
        () => state.change((client) => client.createFolder(parent, name)),
      );
      return;
    } on FriendlyException catch (problem) {
      // A refused name can be corrected. Anything else ends the attempt.
      if (problem.status != 409 && problem.status != 400) {
        _say(messenger, explain(problem));
        return;
      }
      error = problem.message;
    } catch (problem) {
      _say(messenger, explain(problem));
      return;
    }
  }
}

/// Lets the person pick files on this computer and copies them into [folder].
Future<void> addFiles(
  BuildContext context,
  PcState state,
  String folder,
) async {
  if (state.copier != null) return;
  final files = await openFiles(confirmButtonText: 'Add');
  if (files.isEmpty || !context.mounted) return;
  await copyToPhone(context, state, [
    for (final file in files) file.path,
  ], folder);
}

/// Copies files and folders of this computer into [folder] on the phone, asking
/// about taken names. The bottom bar shows the progress.
Future<void> copyToPhone(
  BuildContext context,
  PcState state,
  List<String> localPaths,
  String folder,
) async {
  final messenger = ScaffoldMessenger.of(context);
  if (state.copier != null) {
    _say(messenger, 'Wait for the current copy to finish.');
    return;
  }
  Clash? forAll;
  try {
    final result = await state.copyToPhone(localPaths, folder, (path) async {
      if (forAll case final answer?) return answer;
      if (!context.mounted) return Clash.skip;
      final (answer, all) = await askClash(
        context,
        name: _name(path),
        question:
            'What should happen on the phone? Replacing moves the old file to '
            'the trash.',
      );
      if (all) forAll = answer;
      return answer;
    });
    _say(messenger, copySummary(result));
    if (result.failed.isNotEmpty && context.mounted) {
      await showFailures(context, 'Some files were not copied', result.failed);
    }
  } on CopyCancelled {
    _say(messenger, 'Copy cancelled. Files that were finished are kept.');
  } catch (error) {
    _say(messenger, explain(error));
  }
}

String _what(List<RemoteEntry> items) =>
    items.length == 1 ? items.single.name : '${items.length} items';

/// Says how many changes were made, and which were not.
Future<void> reportChanges(
  BuildContext context,
  ScaffoldMessengerState messenger,
  List<ChangeResult> results,
  String done, {
  int skipped = 0,
  String? problem,
}) async {
  final count = results.where((result) => result.isDone).length;
  final failed = [
    for (final result in results)
      if (!result.isDone)
        '${_name(result.path)}: '
            '${result.error ?? 'Something with that name is already there.'}',
  ];
  final summary = [
    '$done ${countOf(count, 'item')}',
    if (skipped > 0) '$skipped skipped',
    if (failed.isNotEmpty) '${failed.length} failed',
  ].join(', ');
  _say(messenger, problem == null ? summary : '$summary. $problem');
  if (failed.isNotEmpty) {
    await showFailures(context, 'Some items were not changed', failed);
  }
}
