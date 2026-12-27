# Tasks: secret-store

"Run here" means it ran in the authoring sandbox (Flutter 3.50.4, JDK 17, Android SDK 36, no emulator, no D-Bus daemon or keyring, user `root`). "CI only" means it was written but needs an emulator or a real keyring.

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (SS1 to SS10) refer to `requirements.md`; section numbers refer to `design.md`.

- [x] 1. Exceptions and contract suite
  - `lib/platform/secret_exception.dart` (design 3). Doc comment on `SecretStore.backend` (SS2.8).
  - `test/fakes/secret_store_contract.dart` (design 10.1). Run it on `FakeSecretStore`.
  - _Requirements: SS1.2, SS2, SS8.1, SS8.3_
  - Run here.

- [x] 2. Encrypted file store
  - Add the `cryptography` dependency. `lib/adapters/serial_runner.dart`, `encrypted_file_secret_store.dart` (design 5, 7 last paragraph).
  - Tests: contract on a temp folder; modes 0600 and 0700, including the temporary file before it has content; mode tightening and its log line; atomic replace after a simulated crash; wrong key, missing key, bad header, higher version, truncated, tampered; move to `.unreadable` on the next write; raw bytes contain neither password nor ID; `SerialRunner` order and failure isolation.
  - _Requirements: SS2, SS5, SS7.5, SS9.5_
  - Run here (42 tests). The file writing code lives in `secure_files.dart`, shared with the index (task 4). `test/adapters/local_folder_access_test.dart` ("adapters never read a whole file into memory") now skips the two small password files by name.

- [x] 3. Fake Secret Service and `SecretServiceStore`
  - `test/fakes/fake_secret_service.dart` (design 10.3). `lib/adapters/secret_service_store.dart` (design 7).
  - Tests on the fake bus: contract; each state in SS4.4 (no bus, no owner, no collection, timeout, locked, available); prompt accepted, dismissed, never completed (5 s limit with a fake clock or a short injected limit); one prompt per run and `retryUnlock`; attributes and label hold no remote name; items without our schema untouched; session closed after success and after error; 2 second state cache and its reset on error.
  - _Requirements: SS2, SS4, SS7.2_
  - Run here against the fake bus (48 tests).

- [x] 4. `LinuxSecretStore`
  - `secret_index.dart`, `linux_secret_store.dart` (design 6). `initialize()`, `retryUnlock()`.
  - Tests: every row of the transition table (W1 to S1) by name; the five edge cases in design 6.4; `backend` changes and `secrets.backend_changed` log; contract on the fake bus and with no bus; concurrent operations during a move.
  - _Requirements: SS1.4, SS6, SS8.2, SS9.3_
  - Run here (75 tests in the file). While writing the delete tests the design turned out to have a flaw: a keyring item left behind by a delete made while the keyring was away would be readable again when the keyring returned. Fixed with pending deletes in `secrets.index` (requirements SS6.8, design 6.3 and row P1).

- [x] 5. Leak test
  - One sentinel through every store with every failure switch on (design 10.4).
  - _Requirements: SS7, SS9.4_
  - Run here. Checked by a mutation: logging the password in `LinuxSecretStore` made the test fail.

- [x] 6. Android Kotlin
  - `SecretVault`, `KeystoreAead`, `SecretsPlugin`; `MainActivity` registers the plugin (as for `SafPlugin`).
  - JVM tests (`SecretVaultTest`) with a software AES `AeadCipher`: round trip, associated data bound to the ID, tampering, missing key, bad base64, atomic write, one bad entry does not affect others.
  - _Requirements: SS3.1 to SS3.6_
  - Run here: `./gradlew :app:testDebugUnitTest` passes (16 new tests, 44 existing), `:app:assembleDebugAndroidTest` compiles, `flutter build apk --debug` succeeds. `KeystoreAeadTest` (real Keystore) is CI only. Robolectric needed `-Duser.home` pointed at a writable folder here because `/root` is read-only.

- [x] 7. Android Dart client
  - `lib/adapters/android_secret_store.dart`. Tests over an in-memory channel: contract, error code mapping, no `PlatformException` text in any `SecretStoreException`.
  - _Requirements: SS1.1, SS3.4, SS3.5, SS7.2_
  - Run here.

- [x] 8. Wiring
  - `lib/adapters/secret_services.dart`, `secretStoreProvider` in `ui/providers.dart`, `main.dart`. Widget test with the provider overridden by `FakeSecretStore`. Layer test still passes (UI imports no adapter).
  - _Requirements: SS1.1, SS1.3, SS1.4, SS9.7_
  - Run here. The full suite (`flutter test`, `flutter analyze --fatal-infos`, `dart format`) passes.

- [x] 9. CI
  - `ci.yml`: jobs `secrets-linux-keyring` and `secrets-linux-nokeyring` (design 10.2). `android-instrumented.yml`: add `integration_test/secret_store_android_test.dart` and `KeystoreAeadTest` (contract on the real Keystore; delete the key, expect `SecretUnreadable`, then a write recovers). `test/android_manifest_test.dart` unchanged and passing.
  - _Requirements: SS3.6, SS9.1, SS9.2, SS9.6_
  - CI only. The `gnome-keyring` recipe has not been run for this repository, and the sandbox has no D-Bus daemon, so `secret_service_real_test.dart` has not run against a real service. The first run may need changes. Locally, `REQUIRE_SECRET_SERVICE=1` makes the test fail when no keyring answers, and `env -u DBUS_SESSION_BUS_ADDRESS REQUIRE_NO_SECRET_SERVICE=1 flutter test test/adapters/secret_fallback_real_test.dart` passes.

- [x] 10. Documentation
  - `docs/secrets.md` (backends, selection and moves, fallback protection from design 5.4, Flatpak `--talk-name=org.freedesktop.secrets`, AppImage, files for the export to skip). `docs/manual-tests/secret-store.md` (KDE Wallet, GNOME Keyring, Game Mode, Flatpak, Android device). README: dependency and files. Update `SecretStore` and `FakeSecretStore` comments that say `webdav-remote` implements it.
  - _Requirements: SS5.9, SS7.6, SS10_

- [ ] 11. Final check on CI and hardware
  - Both Linux jobs and the instrumented job pass.
  - Run `docs/manual-tests/secret-store.md` at least on a desktop keyring, with the keyring stopped, and in Game Mode. Record the results in the pull request. Decide the open questions in design 11.
  - _Requirements: all_

## Review follow-up (CodeRabbit, PR 13)

- [x] 12. Fix the review findings
  - Cross-process safety: `secrets.lock` (design 5.5), unique temporary files, key created and re-read under the lock, `deleteFilesIfEmpty`. File errors become `SecretStoreFailure`. An index that cannot be read is an error.
  - Linux store: no prompt in the start-up move and pending deletes, `backend` follows a keyring that locks during them, an unreadable file is reported on reads and set aside by writes and deletes.
  - Secret Service: one deadline for the state check, bounded close, a delete that returns a prompt is not done, `IsLocked` and service-gone errors map to `SecretStoreLocked` and `SecretStoreUnavailable`. Found while testing this: errors outside `org.freedesktop.DBus.Error` arrive as `DBusMethodResponseException`, not `DBusErrorException`, so the first version of the mapping never matched a real Secret Service error.
  - Android: an empty or non-string entry is unreadable, a transient keystore failure is not reported as a lost key (API 33 and later), the Keystore test checks that decrypt creates no key.
  - Docs: manual test reads before it writes, README no longer says passwords are never in the data folder, fake channel clears unreadable state on delete.
  - Not changed, with reasons in design 11 item 4: pending deletes by collection, and a damaged index reading as empty.
