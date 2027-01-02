# Save Sync

Save Sync copies game save folders between a Linux laptop (SteamOS-like) and an Android handheld through a WebDAV server or a storage folder such as an SSD. You push a dated snapshot from one device and pull it on the other.

The project is under construction. `docs/requirements.md` is the source of truth, and the specs live in `.kiro/specs/`. So far the project foundation and folder access are in place: project setup, domain models and naming rules, local config, operation log, reading and writing folders on Linux (paths, Flatpak portal) and Android (system folder picker, kept permissions, USB drives), the storage folder remote, the WebDAV remote (HTTPS with a trusted certificate), password storage (Android Keystore, Linux Secret Service, encrypted file fallback) and CI. There is no sync yet and the UI is a placeholder.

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

Android tests (JDK 17 and the Android SDK; the first run downloads Robolectric's Android jars):

```
cd android && ./gradlew :app:testDebugUnitTest              # Kotlin folder access and secret vault on the JVM
cd android && ./gradlew :app:assembleDebugAndroidTest       # compile check of the emulator tests
flutter test integration_test/folder_access_android_test.dart -d <emulator>
flutter test integration_test/secret_store_android_test.dart -d <emulator>
cd android && ./gradlew :app:connectedDebugAndroidTest      # real folder picker on emulated storage
```

The emulator tests run in `.github/workflows/android-instrumented.yml`. Tests that need a USB drive, Flatpak or a Steam Deck are in `docs/manual-tests/folder-access.md`.

## Code layout

```
lib/domain     models and naming rules (pure Dart, no Flutter, no dart:io)
lib/data       local config file and operation log
lib/platform   interfaces: FolderAccess, FolderPicker, RemoteStorage, SecretStore, and the shared connection test
lib/adapters   implementations: Linux and Android folder access, folder pickers, the storage folder remote, the WebDAV remote (`webdav_*.dart`), password stores
lib/engine     the sync engine (pure Dart): typed errors, the retry helper, snapshot listing with file count and size, push, the operation model, startup recovery
lib/ui         screens and providers
```

Dependencies point one way: `domain` <- `data`, `platform` <- `adapters` <- `main.dart`, and `domain`, `platform` <- `engine` <- `ui` <- `main.dart`. `engine` imports only `domain`, `platform` and itself, with no `dart:io` and no Flutter. `ui` does not import `adapters`; `main.dart` wires them through providers. `test/architecture/layer_test.dart` fails when a file breaks this.

Passwords: `docs/secrets.md` describes the three backends, how passwords move between them and what the file fallback does and does not protect. The Linux code talks to the Secret Service over D-Bus with the `dbus` package, so there is no libsecret to install or bundle. The file fallback uses the `cryptography` package (pure Dart). Android password storage is Kotlin code in `android/app/src/main/kotlin/dev/hectorzelaya/save_sync/secrets/`. Real-keyring tests need `gnome-keyring` in a D-Bus session and run in CI (`secrets-linux-keyring`); without one they skip. Manual checks are in `docs/manual-tests/secret-store.md`.

Android folder access is Kotlin code in `android/app/src/main/kotlin/dev/hectorzelaya/save_sync/saf/`. The debug build also contains a test documents provider (`src/debug`), which the release build does not.

Sync engine (spec `snapshot-listing`): `lib/engine/` lists a game's snapshots (newest first) and loads each snapshot's file count and size after the list. `platform/remote_opener.dart` turns a saved remote into a `RemoteStorage`; `adapters/remote_services.dart` implements it and only `main.dart` imports it. `ui/providers.dart` has `snapshotListProvider(gameId)`, a stream that stops its work when the screen leaves. Tests are in `test/engine/` (retry, errors, game target, classification with look-alike names, listing, details, 10,000 files on a fake), `test/adapters/remote_opener_test.dart`, `snapshot_listing_folder_test.dart` (temporary folder), `snapshot_listing_webdav_test.dart` (fake server, password leak check), `snapshot_listing_server_test.dart` (real servers; CI job `webdav-compat` runs it, or run it against rclone with `vars="$(tool/webdav-servers/start.sh rclone)" && eval "$vars" && flutter test test/adapters/snapshot_listing_server_test.dart`) and `test/ui/snapshot_list_provider_test.dart`. The fakes `test/fakes/faulty_remote_storage.dart` and `snapshot_trees.dart` inject failures and build game folders.

Push (spec `push`): `lib/engine/push.dart` copies a game's target folder to its remote as a new snapshot. `PushService.start(config, gameId, confirmed: ...)` returns an `OperationRun` with a `progress` stream, `cancel()` and a `result` that never throws: `PushSucceeded`, `PushNeedsConfirmation` (the empty-folder and clock warnings; ask the user and call again), `PushFailed`, `PushCancelled` or `PushRejected`. The engine reads the target folder through `FolderReader` only, so it cannot write to it. `engine/operations.dart` holds the coordinator (one operation per game) that `pull` and `restore` reuse. A journal (`data/file_operation_journal.dart`, `operations.journal` in the app data folder) records a push before it writes on the remote, and `engine/recovery.dart` (`StartupRecovery`, started from `main.dart`) deletes the partial snapshot of a push that was killed. What a kill leaves behind is in [docs/sync.md](docs/sync.md). `Game.lastPush` is new in `config.json` (`schemaVersion` 3). Tests: `test/engine/` (`push_test.dart`, `push_plan_test.dart`, `push_upload_test.dart`, `push_verify_test.dart`, `remote_ops_test.dart`, `operations_test.dart`, `recovery_test.dart`, `push_kill_test.dart` which kills a push at every remote call, `push_many_files_test.dart`), `test/data/file_operation_journal_test.dart`, `test/adapters/push_folder_test.dart` (temporary folders, 10,000 files, cancel), `push_webdav_test.dart` (fake server, full disk, dropped connection, leak check; the 2 GiB test runs with `RUN_LARGE=1`), `push_server_test.dart` (real servers, CI job `webdav-compat`, or `vars="$(tool/webdav-servers/start.sh rclone)" && eval "$vars" && flutter test test/adapters/push_server_test.dart`) and `test/ui/push_providers_test.dart`. `PUSH_FILES` sets the file count of the server test (10,000 by default).

WebDAV: `docs/webdav.md` describes what the app sends, the URL and base path rules, errors and retries. The client is a thin layer on `dart:io` `HttpClient` with the `xml` package for PROPFIND answers. Tests run an in-process HTTPS server, and `test/fixtures/webdav/` holds a test certificate authority made by `tool/make_webdav_test_certs.py`. Manual checks are in `docs/manual-tests/webdav-remote.md`.

WebDAV trust (spec `webdav-tls`): `http://` remotes need a saved confirmation, and a certificate the system does not trust can be pinned per remote by its SHA-256 fingerprint (`docs/webdav.md`, "Plain HTTP" and "Certificates the system does not trust"). The rule lives in `lib/adapters/webdav_trust.dart`; certificate values are in `lib/domain/models/certificate.dart`. CI job `webdav-tls` tests it against `rclone` with self-signed fixtures. Manual checks are in `docs/manual-tests/webdav-tls.md`.

WebDAV servers (spec `webdav-compat`): CI job `webdav-compat` runs `test/adapters/webdav_server_test.dart` and the large-file test against rclone, Apache `mod_dav_fs`, nginx `dav-ext` and Nextcloud. Their configurations are in `tool/webdav-servers/`; `tool/webdav-servers/start.sh <server>` starts one (Docker, except rclone) and prints the test variables, `stop.sh` stops it. `tool/webdav_capture.dart` saves what a server answers to `test/fixtures/webdav/answers/<server>/`, which `webdav_answers_test.dart` parses in every test run. The compatibility table is in `docs/webdav.md`; other servers are checked with `docs/manual-tests/webdav-compat.md`.

Config migrations live in `lib/data/config_migrations.dart`. Every new persisted field adds a step there and bumps `JsonConfigRepository.currentSchemaVersion` (now 2); the file before a migration is kept as `config.json.v<n>.bak`.

Config (`config.json`) and the operation log (`operations.log`, capped under 1 MB) are stored in the platform's app data folder, which survives app updates. Passwords never enter `config.json` or `operations.log`. On Linux the same folder can hold the encrypted password fallback (`secrets.enc`, `secrets.key`), listed in `docs/secrets.md` with the other files an export must skip. See `docs/logging.md` for the rules on what must never be logged.
