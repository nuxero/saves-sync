# Tasks: project-foundation

Order matters: each task builds on the previous ones and leaves `flutter analyze` and `flutter test` green. Requirement IDs (F1 to F11) refer to `requirements.md`; section numbers refer to `design.md`.

- [x] 1. Create the project skeleton
  - Run `flutter create --platforms=linux,android --org dev.hectorzelaya --project-name save_sync .` in the repo root without overwriting `docs/` or `README.md`.
  - Set `minSdk = 29` explicitly and `android:allowBackup="false"` in the Android files. Remove the default counter app and widget test.
  - Add dependencies `flutter_riverpod`, `path_provider`, `path`. Add `analysis_options.yaml` (design section 8).
  - Create the empty layer folders from design section 1.
  - Add Flutter build outputs and IDE files to `.gitignore`.
  - Verify: `flutter analyze` and `flutter test` pass; `flutter build linux --debug` and `flutter build apk --debug` succeed locally if the SDKs are available. (Builds ran in CI only; see design section 11.)
  - _Requirements: F1.1, F1.2_

- [x] 2. Add the layer boundary test
  - Write `test/architecture/layer_test.dart` that reads every `lib/**/*.dart` and checks import lines against the dependency rule (F1.3).
  - Include a self-test with sample violating sources so the checker itself is proven to fail.
  - _Requirements: F1.3, F1.4_

- [x] 3. Implement the naming rules with tests (table-driven)
  - [x] 3.1 Device name: `normalizeDeviceName`, `validateDeviceName`, typed errors and messages. Table tests per design section 10.
    - _Requirements: F3, F11.1, F11.2_
  - [x] 3.2 Game folder name: `gameFolderName`, ASCII-only lowercase helper, `validateGameLabel`, `folderNameChanges`. Table tests including unicode labels and labels that become empty.
    - _Requirements: F4, F11.1, F11.2_
  - [x] 3.3 Snapshot name: `SnapshotName` (`folderName`, `tryParse`, `compareTo`), `PartialSnapshot`, `filterSnapshots`, `sortNewestFirst`. Table tests for format, parse (malformed names), sort (same-second), plus the seeded round-trip test.
    - _Requirements: F5, F11.1, F11.2, F11.3_

- [x] 4. Implement the domain models
  - `DeviceSettings`, sealed `Remote` (`WebDavRemote`, `StorageFolderRemote`), `Game`, `AppConfig` with equality, `copyWith`, JSON conversion.
  - Tests: JSON round trip per type, unknown type value throws a clear `FormatException`, missing optional fields get defaults, unknown extra fields are ignored, `Remote` JSON never contains a `password` key.
  - _Requirements: F2_

- [x] 5. Implement config persistence
  - Define `ConfigRepository` in `domain`. Implement `JsonConfigRepository` in `data` (atomic write, serialized `update`, corrupt-file handling, version check, migration hook) and `InMemoryConfigRepository`.
  - Add `app_dirs.dart` with a directory override.
  - Tests with a temp directory: all cases in design section 10, including an injected rename failure that leaves the old file intact.
  - _Requirements: F6_

- [x] 6. Implement the operation log
  - Define `LogEntry`, `OperationLog` and the pure `redact` function in `domain`. Implement `FileOperationLog` in `data` (JSON Lines, 1,000,000-byte cap, trim to 80%, oversize-entry truncation, queue, swallowed failures) and an in-memory version.
  - Add `docs/logging.md` with the "never log" rule for later specs (design section 5.3).
  - Tests: redaction table, cap across 10,000 appends, corrupt line skipped, concurrent adds, a leak test that pushes a fake password and `Authorization` header through every public method and greps the file.
  - _Requirements: F7_

- [x] 7. Define the platform interfaces and test doubles
  - Add `RelPath`, `CancelToken`, `StorageException` hierarchy, `RemoteEntry`, `RemoteStorage`, `FolderRef`, `FolderEntry`, `ByteSink`, `FolderAccess`, `SecretBackend`, `SecretStore` under `lib/platform/`. Document in each file which spec implements it.
  - Add `test/fakes/` in-memory fakes and contract tests: `RelPath` rejects `..`, `.`, `/`, `\`, empty and NUL segments; fake `rename` refuses to overwrite; `createFolder` on an existing folder throws `RemoteAlreadyExists`; cancellation throws `RemoteCancelled`; a streamed upload and download round trip with progress.
  - _Requirements: F9_

- [x] 8. Build the placeholder UI
  - Providers (`configRepositoryProvider`, `appConfigProvider`), `App` routing logic, `DeviceNameField`, `DeviceNameScreen`, `HomeScreen`, `SettingsScreen`, too-new-config error screen. Wire real storage in `main.dart` with the log opened at startup and a log entry for app start.
  - Widget tests with the in-memory repository: first run shows only the name screen; invalid input shows the message and disables Save; `HADES-1` is shown as `hades-1`; saving goes to home; settings edit persists and applies; a stored name skips the first-run screen; too-new config shows the error.
  - _Requirements: F8_

- [x] 9. Add CI
  - Write `.github/workflows/ci.yml` per design section 8 with a pinned Flutter version and `contents: read` permission.
  - Verify the workflow passes on the pull request. Record the Flutter version used in the README.
  - _Requirements: F10_

- [x] 10. Update documentation
  - Update `README.md` with how to run, test and build, and the layer rules. Decisions D1 to D6 are marked as confirmed in `design.md`.
  - _Requirements: F1_

- [x] 11. Final check
  - Run `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test`. Confirm every F-requirement has a test or a documented reason.
  - Start the Linux build and confirm the first-run screen appears, then the home screen after saving a name (manual check, noted in the PR). NOT DONE: the sandbox has no display or GTK headers. The widget tests cover the same flow; the manual check is left to the reviewer.
  - _Requirements: all_
