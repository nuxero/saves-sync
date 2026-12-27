# Tasks: folder-access

Order matters: each task builds on the previous ones and leaves `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (FA1 to FA13) refer to `requirements.md`; section numbers refer to `design.md`.

"Run here" means it ran in the authoring sandbox (Flutter 3.50.4, JDK 17, Android SDK 36, no emulator, no GTK headers, user `root`). "CI only" means it was written and compiled but needs an emulator, a non-root user or a desktop session.

- [x] 1. Rules and interface changes
  - `lib/domain/rules/folder_overlap.dart`: `FolderRelation`, `compareSegments`, `TreeUri`, `compareTreeUris` (design 7).
  - `ByteSink.flush`, `FolderAccess.list` and `compare`, `pipeToSink` (design 2). `StorageAccessLost.reason`. New `FolderPicker`.
  - Update `FakeFolderAccess` (list, compare, flush, chunked reads) and `FakeTree` (root cannot be deleted).
  - Tests: overlap tables (segments, tree URIs, URI parsing, `overlaps`), fake contract.
  - _Requirements: FA1.2, FA6.2, FA7.2, FA8.1, FA8.5 to FA8.7_

- [x] 2. Layer for implementations
  - Add the `adapters` layer to `test/architecture/layer_test.dart` with self-test rows. Add dependencies `file_selector_linux`, `file_selector_platform_interface`, `dbus`, dev `integration_test`.
  - _Requirements: FA1.1, FA13.4_

- [x] 3. Shared contract suite
  - `test/fakes/folder_access_contract.dart`: stat, walk (order), list, read and write (chunks, overwrite, missing parent), createFolder, rename (no overwrite, into itself, move), delete, cancel, free space. Run it on the fake.
  - _Requirements: FA1.3, FA5_

- [x] 4. Linux `LocalFolderAccess`
  - `local_folder_access.dart`, `local_errors.dart` (errno table, `rootProblem`), `free_space.dart` (`df`), `portal_paths.dart` (parse and D-Bus lookup).
  - Tests: contract on a temp folder; symbolic links; file names `RelPath` cannot hold; relative roots; exclusive create race; lost access for every operation; no absolute path in messages; 64 MiB streaming with checksum; sparse file over 4 GiB; no whole-file reads in `lib/adapters`; `df` parsing table; errno table; portal path table; D-Bus `Info` against a pure-Dart fake bus with the real signature; `compare` with symlinks, missing folders, case, portal paths.
  - _Requirements: FA2, FA3.4, FA5, FA6, FA7, FA8.2 to FA8.4_
  - Run here, except two tests that need a non-root user (unreadable root, read-only folder). They skip as root and run in CI.

- [x] 5. `StorageFolderRemote` and test connection
  - `storage_folder_remote.dart`, `lib/platform/connection_test.dart`.
  - Tests: `remoteStorageContract` on a real folder and on the fake; upload length checks, cancel, source failure and sink failure remove the partial file; `.partial-` rename; `testRemoteStorage` on success, per-step failure, folder rename refused, lost access, leftovers, untouched user entries, random names that never parse as snapshots.
  - _Requirements: FA9, FA10_

- [x] 6. Linux picker
  - `linux_folder_picker.dart` with `file_selector_platform_interface`. Typed path rules, Flatpak hint.
  - Tests with a fake selector.
  - _Requirements: FA2.2, FA2.3, FA3.1, FA3.3, FA11_
  - The GTK dialog itself and the Flatpak portal dialog: manual test sections C and D.

- [x] 7. Android Kotlin
  - `SafOps`, `SafErrors`, `SafPicker`, `SafPlugin`; `MainActivity` registers the plugin. Debug-only `TestDocumentsProvider` and `PickerTestActivity`.
  - JVM tests (`SafOpsTest`, 35 tests) with Robolectric.
  - _Requirements: FA4, FA5, FA6.4, FA6.5, FA7, FA12.3_
  - Run here: `./gradlew :app:testDebugUnitTest` passes, `:app:assembleDebugAndroidTest` compiles.

- [x] 8. Android Dart client
  - `android_folder_access.dart`, `android_folder_picker.dart`, `folder_services.dart`. Providers in `ui/providers.dart`, wiring in `main.dart`.
  - Tests with an in-memory channel that speaks the same protocol: the contract, pull-based reads, handle cleanup on cancel and error, write errors, lost access, name and size edge cases, error code table.
  - _Requirements: FA1.1, FA1.4, FA6.4, FA11_

- [x] 9. Android emulator tests
  - `integration_test/folder_access_android_test.dart`, `SafPickerTest`, `ManifestPermissionsTest`, `test/android_manifest_test.dart`.
  - `.github/workflows/android-instrumented.yml`, and the JVM tests and the compile check in the `build-android` job of `ci.yml`.
  - _Requirements: FA4.5, FA13.2_
  - The first CI run of the emulator tests failed in `androidTest` for setup reasons (old `androidx.test` 1.3.0 from the `integration_test` plugin; a permission assertion that did not allow the one Android adds itself). Fixed by raising the debug `androidx.test` versions. The Dart integration tests passed on both APIs in that run. The second run reached the real picker and found two bugs against the real external storage provider: a missing child is reported as `IllegalArgumentException` (every create failed), and the roots query is refused to a tree grant (`freeSpace` reported lost access). Both fixed, with matching switches in `TestDocumentsProvider` and JVM tests. It also showed that the Android 10 picker button says `Allow access to "<folder>"` instead of "Use this folder". `test/android_manifest_test.dart` runs here.

- [x] 10. Documentation
  - `docs/manual-tests/folder-access.md` (USB OTG, AppImage, Flatpak, Steam Deck). README: layers, dependencies, how to run each test layer. Design decisions D1 to D7 recorded.
  - _Requirements: FA13.3, FA13.4_

- [ ] 11. Final check on CI and hardware
  - Open the pull request. Confirm `ci.yml` and `android-instrumented.yml` pass (API 29 and 34). 
  - Run `docs/manual-tests/folder-access.md` sections A, C and D at least once and record the results in the pull request. Decide D4 and the volume-root question from the results.
  - _Requirements: all_
