/// Lets the person pick a folder or files of this computer.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:file_selector/file_selector.dart';
import 'package:win32/win32.dart';

bool _isOpen = false;

/// Null when the person chose none.
Future<String?> pickComputerFolder({
  required String confirm,
  String? initial,
}) async {
  if (!Platform.isWindows) {
    return getDirectoryPath(
      initialDirectory: initial,
      confirmButtonText: confirm,
    );
  }
  final picked = await _pick(confirm, initial, isFolder: true);
  return picked.firstOrNull;
}

/// Empty when the person chose none.
Future<List<String>> pickComputerFiles({required String confirm}) async {
  if (!Platform.isWindows) {
    final files = await openFiles(confirmButtonText: confirm);
    return [for (final file in files) file.path];
  }
  return _pick(confirm, null, isFolder: false);
}

/// Windows loads Explorer and its extensions before it shows the dialog, which
/// can take seconds. On the thread of the window, as file_selector does it, the
/// app would not respond all that time. So the dialog gets another thread.
Future<List<String>> _pick(
  String confirm,
  String? initial, {
  required bool isFolder,
}) async {
  // The window still takes clicks until the dialog shows.
  if (_isOpen) return const [];
  _isOpen = true;
  try {
    final owner = GetActiveWindow();
    return await Isolate.run(() => _show(owner, confirm, initial, isFolder));
  } finally {
    _isOpen = false;
  }
}

/// Without a pause, so that all of it runs on one thread, as COM requires.
List<String> _show(int owner, String confirm, String? initial, bool isFolder) {
  _check(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED));
  try {
    return using((arena) {
      // Released here, not by a finalizer on whatever thread comes by.
      T own<T extends IUnknown>(T object) {
        object.detach();
        arena.onReleaseAll(object.release);
        return object;
      }

      GUID guid(Pointer<GUID> at, String text) => at.ref..setGUID(text);
      final clsid = arena<GUID>();
      final iid = arena<GUID>();
      guid(clsid, CLSID_FileOpenDialog);
      guid(iid, IID_IFileOpenDialog);
      final created = arena<COMObject>();
      _check(
        CoCreateInstance(
          clsid,
          nullptr,
          CLSCTX_INPROC_SERVER,
          iid,
          created.cast(),
        ),
      );
      final dialog = own(IFileOpenDialog(created));

      final options = arena<Uint32>();
      _check(dialog.getOptions(options));
      _check(
        dialog.setOptions(
          options.value |
              FOS_FORCEFILESYSTEM |
              (isFolder ? FOS_PICKFOLDERS : FOS_ALLOWMULTISELECT),
        ),
      );
      _check(dialog.setOkButtonLabel(confirm.toNativeUtf16(allocator: arena)));
      if (initial != null) {
        guid(iid, IID_IShellItem);
        final folder = arena<COMObject>();
        final found = SHCreateItemFromParsingName(
          initial.toNativeUtf16(allocator: arena),
          nullptr,
          iid,
          folder.cast(),
        );
        // It may be gone. The dialog then starts elsewhere.
        if (SUCCEEDED(found)) {
          final item = own(IShellItem(folder));
          // Windows wants the object itself, not our cell that points to it.
          _check(dialog.setFolder(item.ptr.ref.lpVtbl.cast()));
        }
      }

      final shown = dialog.show(owner);
      if (shown == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return [];
      _check(shown);

      final list = arena<COMObject>();
      _check(dialog.getResults(list.cast()));
      final items = own(IShellItemArray(list));
      final count = arena<Uint32>();
      _check(items.getCount(count));
      return [
        for (var i = 0; i < count.value; i++) _path(items, i, arena, own),
      ];
    });
  } finally {
    CoUninitialize();
  }
}

String _path(
  IShellItemArray items,
  int index,
  Arena arena,
  T Function<T extends IUnknown>(T) own,
) {
  final found = arena<COMObject>();
  _check(items.getItemAt(index, found.cast()));
  final item = own(IShellItem(found));
  final name = arena<Pointer<Utf16>>();
  _check(item.getDisplayName(SIGDN_FILESYSPATH, name));
  try {
    return name.value.toDartString();
  } finally {
    CoTaskMemFree(name.value);
  }
}

void _check(int result) {
  if (FAILED(result)) throw WindowsException(result);
}
