# Tasks: push

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (PU1 to PU11) refer to `requirements.md`; section numbers refer to `design.md`.

Record for each task whether it ran in the authoring sandbox ("Run here") or needs the GitHub Actions runner ("CI only"), as the earlier specs did. Docker is not available in the authoring sandbox, so the Apache, nginx and Nextcloud runs of task 10 are CI only unless they run from the `chroot` that `webdav-compat` used.

- [x] 1. `FolderReader`, persisted data and the journal
  - `FolderReader` in `platform/folder_access.dart`, `FolderAccess implements FolderReader` (section 3.3), and the layer rule of PU1.5 with a test case.
  - `LastPush`, `Game.lastPush`, `migrateV2ToV3`, `currentSchemaVersion` 3, and the config tests that mention the version (section 10).
  - `OperationJournal`, `FileOperationJournal` and `InMemoryOperationJournal` (section 8.1) with tests: round trip, update, remove, a corrupt file, a failing write, two records.
  - _Requirements: PU1_
  - Run here. 11 journal tests, the `lastPush` model and migration tests (v1 to v3 and v2 to v3), and four layer-test cases for the `FolderAccess` rule. The layer rule ignores comment lines.

- [x] 2. Operation model
  - `engine/operations.dart`: coordinator, lease, run, progress with the throttle (section 2), and `operations_test.dart` with a fake clock.
  - `SyncError`: the six new kinds, the `overlap` field and the messages of section 9, with a test per row.
  - _Requirements: PU2.1 to PU2.5, PU2.7, PU2.9, PU10.3_
  - Run here. `OperationRun.completed` builds a run that is over at once (busy rejections).

- [x] 3. Test fakes
  - `FaultyRemoteStorage` hooks, `failAfterBytes`, `snapshotState`; `FakeTree.clone()`; `RecordingFolderAccess` (section 12.1), each with tests of its own.
  - A builder for target trees (nested, empty folders, a 0-byte file, Unicode and spaces, the 10,000-file tree) in `test/fakes/snapshot_trees.dart`.
  - _Requirements: PU11.1_
  - Run here. `FaultyRemoteStorage` got `onCall` and `cutUpload(path, afterBytes)`, not a byte gate (a gate inside a stream would hang a fake that never watches its token). `snapshotState` became `FakeTree.clone()` and `FakeRemoteStorage(tree:)`. Tests for the fakes are in `test/fakes/push_fakes_test.dart`. `InMemoryConfigRepository.current` reads the config inside a synchronous hook.

- [x] 4. Scanning and remote helpers
  - `engine/push_plan.dart` (section 4) with `push_plan_test.dart`: order, counts, empty target, only empty folders, unknown size, `tooLarge` by depth and by count, access lost, cancel.
  - `engine/remote_ops.dart` (section 6.3) with `remote_ops_test.dart`: every ambiguous repeat of `createFolderOnce`, `renameChecked` and `deleteTree`.
  - _Requirements: PU4, PU6.5, PU7.3_
  - Run here.

- [x] 5. Upload and check
  - `engine/push_upload.dart` (section 6.2): the pool, the counting stream, progress, the error order, the limit of 3.
  - `engine/push_verify.dart` (section 6.5) with a test per difference, including two names that differ by case on a case-insensitive fake.
  - _Requirements: PU6.4 to PU6.8, PU7.1_
  - Run here. `PushLimits` lives in `push_plan.dart`. A folder that cannot be listed because a file took its place counts as one difference.

- [x] 6. `PushService`
  - `engine/push.dart` (sections 5 and 6): the order of checks, warnings and `confirmed`, the names, the write steps, the rename, the failure path with the cleanup, cancel, `lastPush`, and the log entries of section 9.
  - `push_test.dart` (section 12.3) and `push_many_files_test.dart` (10,000 files on `FakeRemoteStorage`).
  - _Requirements: PU2.6, PU2.8, PU3, PU5, PU6, PU7, PU8, PU10, PU11.2, PU11.4_
  - Run here. 10,000 files on `FakeRemoteStorage` take about 1 s. Two tests run a failure and a cancel at every remote call of a clean push (about 30 calls each) and check that no partial and no journal record is left.

- [x] 7. Journal use and startup recovery
  - The journal calls in `PushService` (PU9.1), `engine/recovery.dart` with `PushRecovery` (section 8.2), and `recovery_test.dart`: each case (a) to (g) of PU9.4, `deferred` on each kind of remote error, two runs in a row, an unknown kind.
  - `push_kill_test.dart` (section 12.2): the kill at every remote call, recovery, and the five checks; the unreachable remote; the double run.
  - Check the table of design section 7 against what the test finds, and fix the table where they differ.
  - _Requirements: PU9, PU11.3_
  - Run here. The kill test runs two scenarios (a push that works, and one that fails at the third upload and cleans up), every moment before and after each remote call, and three checks on each. The table of design section 7 matched what the test finds; no row changed.

- [x] 8. Wiring
  - `ui/providers.dart` (section 11), `main.dart` (journal, coordinator, recovery after `runApp`), and `push_providers_test.dart`.
  - _Requirements: PU10.5, PU11.8, PU9.6_
  - Run here.

- [x] 9. Integration tests on a temporary folder and the fake WebDAV server
  - `push_folder_test.dart` and `push_webdav_test.dart` (section 12.4), including 10,000 files on a temporary folder, the cancel mid-upload, the target unchanged check, the full disk and the dropped connection, the leak check, and the 2 GiB stream.
  - _Requirements: PU11.4 to PU11.7_
  - Run here. The 2 GiB test runs with `RUN_LARGE=1`: 58 s, memory grew by 37 MiB. 10,000 files on a temporary folder take 8 s.

- [x] 10. Real servers and CI
  - `push_server_test.dart` (section 12.4). Run it against rclone here: `vars="$(tool/webdav-servers/start.sh rclone)" && eval "$vars" && flutter test test/adapters/push_server_test.dart`.
  - Add the file to the test step of the `webdav-compat` job. Check that every entry stays under 30 minutes; use 2,000 files on Nextcloud through `PUSH_FILES` if needed.
  - Record in design a new section 15 with the upload time of the 10,000-file push per server.
  - _Requirements: PU11.4, PU11.7_
  - Run here against rclone 1.68.2: all 6 tests, 10,000 files in 22 s. Apache, nginx and Nextcloud: CI only. `PUSH_FILES` is 2,000 for Nextcloud in `ci.yml`.

- [x] 11. Documentation
  - `docs/sync.md`: what a push does, the table of design section 7 in plain words, what the user sees after an interrupted push, the symbolic-link rule.
  - README: the new engine files, the journal, and the new test files.
  - `docs/webdav.md`, "Errors and retries": the note that pushes repeat `upload` and check `createFolder`, `rename` and `delete` with `stat`.
  - _Requirements: PU1, PU4.4, PU9_
  - Run here.

- [x] 12. Final check on CI
  - `check`, every `webdav-compat` entry and the other jobs pass. Fill design section 15 and the "Results" of the pull request. Answer the open points of design section 14 that the runs settled (1, 2 and 4).
  - _Requirements: all_
  - CI only. Run `53248186062` on commit `1da4052` passed in every job: `check`, the keyring jobs, the Linux and Android builds, the trust job and all four `webdav-compat` entries (rclone, Apache and nginx took 23 s to 49 s for 10,000 files; Nextcloud 450 s for 2,000 files and 16 minutes in all). Design section 15 has the table and the open points the runs settled.
