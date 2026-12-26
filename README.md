# Save Sync

Save Sync copies game save folders between a Linux laptop (SteamOS-like) and an Android handheld through a WebDAV server or a storage folder such as an SSD. You push a dated snapshot from one device and pull it on the other.

The project is under construction. `docs/requirements.md` is the source of truth, and the specs live in `.kiro/specs/`. So far the project foundation is in place: project setup, domain models and naming rules, local config, operation log, interfaces for later specs, and CI. There is no sync yet and the UI is a placeholder.

## Requirements to build

- Flutter 3.50.4 (stable). CI pins this version.
- Linux desktop (x86_64): `clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev`.
- Android: JDK 17 and the Android SDK. Minimum Android version is 10 (API 29). Application ID: `dev.hectorzelaya.save_sync`.

## Commands

```
flutter pub get
dart format --output=none --set-exit-if-changed .
flutter analyze --fatal-infos
flutter test
flutter run -d linux
flutter build apk --debug
```

## Code layout

```
lib/domain     models and naming rules (pure Dart, no Flutter, no dart:io)
lib/data       local config file and operation log
lib/platform   interfaces that later specs implement: FolderAccess, RemoteStorage, SecretStore
lib/ui         screens and providers
```

Dependencies point one way: `domain` <- `data`, `platform` <- `ui` <- `main.dart`. `test/architecture/layer_test.dart` fails when a file breaks this.

Config (`config.json`) and the operation log (`operations.log`, capped under 1 MB) are stored in the platform's app data folder, which survives app updates. Passwords are never stored there. See `docs/logging.md` for the rules on what must never be logged.
