# Tasks: snapshot-listing

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (SL1 to SL9) refer to `requirements.md`; section numbers refer to `design.md`.

Record for each task whether it ran in the authoring sandbox ("Run here") or needs the GitHub Actions runner ("CI only"), as the earlier specs did. Docker is not available in the authoring sandbox, so the Apache, nginx and Nextcloud runs of task 8 are CI only unless they run from the `chroot` that `webdav-compat` used.

- [ ] 1. Engine layer and test fakes
  - Add `engine` to the layer test (section 2): allowed imports, pure, no Flutter, importable by `ui` only. A test case for each new rule (an `engine` file importing `dart:io`, `adapters` importing `engine`).
  - `test/fakes/faulty_remote_storage.dart` with rules, gates, call records and in-flight counts, and `FakeRemoteOpener` (section 12.1), with tests of their own.
  - `test/fakes/snapshot_trees.dart`: builders for a game folder with snapshots, partials and the look-alike names of section 12.2, and for the 10,000-file tree.
  - _Requirements: SL1.1, SL9.1_

- [ ] 2. Errors and retry helper
  - `engine/sync_error.dart` with the mapping of section 9 and a test per row.
  - `engine/retry.dart` (section 5) with `retry_test.dart` (section 12.3), using a fake `Wait` that records the delays.
  - _Requirements: SL3, SL7_

- [ ] 3. Remote from the configuration
  - `platform/remote_opener.dart`, `adapters/remote_services.dart` (section 4.1), `engine/game_target.dart` (section 4.2).
  - `remote_opener_test.dart` and `game_target_test.dart`.
  - _Requirements: SL2_

- [ ] 4. Listing
  - `engine/game_folder.dart` (section 6.1) with the look-alike table.
  - `SnapshotListing.listIn` and `list` (sections 6.2, 6.3), with the log entries of section 10.
  - The listing part of `snapshot_listing_test.dart`.
  - _Requirements: SL4, SL6.6, SL8.1_

- [ ] 5. File count and total size
  - `engine/snapshot_details.dart` (section 7) and `snapshot_details_test.dart`, including the concurrency limit of D9 and the stop rule of D6.
  - `many_files_test.dart`.
  - _Requirements: SL5, SL8.2, SL9.3_

- [ ] 6. The stream and the providers
  - `SnapshotListing.watch` (section 8) and the state tests in `snapshot_listing_test.dart`, including an unexpected exception that arrives as a state.
  - `remoteOpenerProvider`, `snapshotListingProvider` and `snapshotListProvider` in `ui/providers.dart`, the override in `main.dart` (section 11), and `snapshot_list_provider_test.dart`.
  - _Requirements: SL2.6, SL6_

- [ ] 7. Integration tests on a temporary folder and the fake WebDAV server
  - `snapshot_listing_folder_test.dart` and `snapshot_listing_webdav_test.dart` (section 12.3), including the 10,000-file tree on the temporary folder and the password leak check.
  - _Requirements: SL8.3, SL9.3, SL9.4_

- [ ] 8. Real servers and CI
  - `snapshot_listing_server_test.dart` (section 13). Run it against rclone here: `vars="$(tool/webdav-servers/start.sh rclone)" && eval "$vars" && flutter test test/adapters/snapshot_listing_server_test.dart`.
  - Add the file to the test step of the `webdav-compat` job. Check that every entry stays under 30 minutes; apply the Nextcloud fallback of section 13 if needed.
  - Record in design section 15 the upload and details times of the 10,000-file group per server.
  - _Requirements: SL9.3, SL9.5_

- [ ] 9. Documentation
  - README: the `engine` layer in the code layout, and the new test files.
  - `docs/webdav.md`, "Errors and retries": the retry numbers (4 attempts, 1 s, 2 s, 4 s) and where the helper lives.
  - _Requirements: SL1, SL3_

- [ ] 10. Final check on CI
  - `check`, every `webdav-compat` entry and the other jobs pass. Fill design section 15 and the "Results" of the pull request.
  - _Requirements: all_
