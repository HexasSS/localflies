# localflies

Android phone app (server) and Windows app (client) from one Flutter codebase.
The behaviour is defined in docs/spec.md. Update it when behaviour changes.

## Commands

- `flutter analyze` must report no issues
- `flutter test` runs everything; `flutter test --name '<text>'` runs a part
- `dart run tool/fake_phone.dart <folder>` stands in for a phone
- `flutter build windows` works only on Windows, `flutter build apk` needs the
  Android SDK. CI does both.

## Layout

- `lib/core/` protocol, security, copying. No Flutter imports, so it runs in
  plain Dart and in tests.
- `lib/phone/` and `lib/pc/` screens and state
- `android/app/src/main/kotlin/` what Dart cannot do: photo index, previews,
  background service
- `windows/runner/background.cpp` starting with Windows, the icon near the clock
  and running only once. CI tries it with `tool/check_windows_background.ps1`
- `lib/pc/computer_picker.dart` folder and file dialogs. Do not call
  `file_selector` elsewhere: on Windows it stops the window while it opens.

## Rules

- The app was called localfiles. Identifiers keep that name (package and
  application id, `.localfiles-*` files on the phone, protocol strings,
  Windows `ProductName`). Renaming them would lose pairings or trashed files.
- Every request except pairing goes through `_authorize`, and every path from
  the network through `SharedTree.resolve`. Never build a path another way.
- The PC checks the phone's certificate fingerprint before it sends anything.
- Never overwrite or delete a file without asking the person. On the phone, all
  changes go through `PhoneChanges`, which only ever deletes from its trash.
- From the PC, send changes with `PcState.change` and reads with `PcState.ask`.
- Copies go to a `.part` file that is renamed only when complete.
- Copy file contents with `PcClient.transfer`, which works in an isolate of its
  own. In the window's isolate, network data waits for the window.
- Changes to pairing, access or copying need a test in `test/`. File operations
  are in `test/changes_test.dart`, the photo backup in
  `test/photo_backup_test.dart`, everything else in `test/core_test.dart`.
- UI imports `package:material_ui/material_ui.dart`, not
  `package:flutter/material.dart`.
