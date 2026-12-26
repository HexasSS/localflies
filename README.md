# localflies

Browse the photos and files on your Android phone from a Windows PC, over your
own Wi-Fi. No cable, no cloud, no account.

It borrows its approach to finding devices and encrypting traffic from
[LocalSend](https://github.com/localsend/localsend), but it is a separate app
and does not exchange files with LocalSend.

## Status

| Step | What | State |
| --- | --- | --- |
| 1 | [Specification](docs/spec.md) | Done |
| 2 | Pair, browse photos and folders, copy to the PC | Done |
| 3 | Copy to the phone, new folder, move, rename, delete and restore, drag and drop, storage map, clean up, duplicates, photo backup | Done |
| 4 | Testing on a real phone and PC, installer | In progress |

## Use it

1. Start localflies on the phone, allow file access, and turn on sharing.
2. Tap **Pair a computer** on the phone.
3. Start localflies on the PC and choose the phone.
4. Compare the six-digit code on both screens and confirm on both.

Windows may ask to allow localflies on private networks. Allow it.

## Build it

Install [Flutter](https://docs.flutter.dev/get-started/install) 3.50, then:

```
flutter pub get
flutter test             # all automated tests
flutter build apk        # the phone app (needs the Android SDK)
flutter build windows    # the PC app (only on Windows)
```

GitHub also builds both apps on every push. To publish them, run the **Release**
workflow in the **Actions** tab. Downloads are on the **Releases** page.

The phone installs an update over the old version only when the same key signed
both. That key is in the repository secrets `ANDROID_KEYSTORE_BASE64` and
`ANDROID_KEYSTORE_PASSWORD`. `tool/make_signing_key.ps1` makes it and helps to
store it. Keep a private copy: without the key, every phone has to uninstall and
pair again. Never commit it.

To try the PC app without a phone, share a folder on the same computer:

```
dart run tool/fake_phone.dart path/to/some/folder
```
