# Requirements: push

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed specs come first: `project-foundation` ("F<n>.<m>": models, `SnapshotName`, `PartialSnapshot`, `OperationLog`, `ConfigRepository`, the schema-version rule), `folder-access` ("FA<n>.<m>": `FolderAccess`, `compare`, the storage folder remote, symbolic-link rules), `secret-store` ("SS<n>.<m>"), `webdav-remote` ("WD<n>.<m>": size check after `PUT`, which operations are safe to repeat), `webdav-tls` ("WT<n>.<m>"), `webdav-compat` ("WC<n>.<m>": the server matrix) and `snapshot-listing` ("SL<n>.<m>": the `engine` layer, `RemoteOpener`, `withRetry`, `SyncError`, `resolveGame`, `SnapshotListing.listIn`).

## Scope

In scope: pushing a game's target folder to its remote as a new snapshot (R4.1 to R4.10); the folder overlap check before it (R3.10, R3.11); the operation model that `pull` and `backup-restore` reuse (one operation at a time per game, progress, cancel, typed results, confirmations returned as decisions); what the remote holds if the app dies at each step (R10.6); a journal of running operations and a startup recovery step that later specs extend; recording the last push of a game (the field that R8.6 needs); typed errors (R10.4) and operation log entries (R10.5); the providers the UI will read.

Out of scope: remote retention after a push, and deleting snapshots or old partials by hand (`remote-retention`); pull, local backups and restore (`pull`, `backup-restore`); the last pull time and the applied snapshot (R5.13, added by `pull`); any screen, and showing times in local time (R8.7, `sync-ui`); keeping the app alive in the background on Android (open point 14.3).

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### PU1. Layers, interfaces and persisted data

**User story:** As a developer, I want the push code to be unable to write to the target folder and to depend on neither a platform nor a remote type, so that R4.10 and the "two interfaces only" rule are checked by the compiler and the layer test.

1.1 THE push code SHALL live in `lib/engine/` and follow the layer rule of SL1.1 (imports `domain`, `platform` and `engine` only; no `dart:io`, no `dart:ui`, no Flutter).
1.2 `platform` SHALL define `FolderReader` with the read-only methods of `FolderAccess`: `walk`, `list`, `openRead`, `stat`, `freeSpace` and `compare`. `FolderAccess` SHALL implement it, with no change to its own methods. THE push code SHALL take the target folder as a `FolderReader`, so it cannot call `openWrite`, `createFolder`, `rename` or `delete` on it. (Traces to: 4.10)
1.3 `domain` SHALL define `OperationJournal` (design 8.1): a small list of records of operations that have started and not yet ended, and that the app reads at the next start. `data` SHALL implement it as a file in the app data folder, and tests SHALL use an in-memory version. THE journal SHALL hold no password, URL, folder locator, label or file name.
1.4 `Game` SHALL get an optional `lastPush` (the snapshot name and the UTC time the push ended). `schemaVersion` SHALL go from 2 to 3 with a migration that adds `lastPush: null` to every game, as F6.9 demands. THE older app SHALL refuse the new file through `ConfigTooNewException`. (Traces to: 8.6, 11.4)
1.5 THE layer test SHALL keep passing and SHALL get one rule: no file in `lib/engine/` names `FolderAccess` (whole word), only `FolderReader`. A test case SHALL show that the rule catches a file that does. (Traces to: 4.10)

### PU2. The operation model

**User story:** As the UI, I want one object per running operation that I can watch, cancel and wait for, and one rule that keeps two operations from touching the same game.

2.1 `engine` SHALL define `OperationCoordinator`. `tryBegin(gameId, kind)` SHALL return a lease, or null when an operation already runs for that game. `release()` on a lease SHALL be safe to call more than once. THE coordinator SHALL expose the games that are busy and the kind of each, as a stream and as a current value, for the UI. Operations on different games MAY run at the same time. (Traces to: the prompt of spec 4.2)
2.2 `OperationKind` SHALL hold `push` now. `pull` and `restore` SHALL be added by their specs.
2.3 AN operation SHALL be an `OperationRun<R>` with: `progress`, a broadcast stream of `OperationProgress`; `latest`, the last progress value; `result`, a `Future<R>` that completes exactly once and never with an error; and `cancel()`. (Traces to: 4.8)
2.4 `OperationProgress` SHALL hold the phase (`scanning`, `preparing`, `uploading`, `verifying`, `finishing`, `cleaningUp`), the files done and total, and the bytes done and total. THE totals SHALL be known from the end of `scanning` on. THE stream SHALL NOT emit more than once per 100 ms except for a change of phase, and SHALL emit the final value before `result` completes. (Traces to: 4.8)
2.5 `cancel()` SHALL stop the work through a `CancelToken` and SHALL be safe to call at any time, including after the result. IT SHALL end the run through the cleanup of PU8 and not through an exception.
2.6 A confirmation SHALL be a decision returned to the caller, never a callback or a UI call. `PushService.start(config, gameId, {confirmed})` SHALL return a run whose result is `PushNeedsConfirmation` with the list of warnings, when at least one warning of PU5 applies and is not in `confirmed`. THE call SHALL then have written nothing on the remote and nothing in the journal, and SHALL have released its lease. THE caller asks the user and calls `start` again with the confirmed kinds.
2.7 WHEN an operation already runs for the game, THE result SHALL be `PushRejected` with the error kind `operationBusy`, and nothing SHALL be read or written.
2.8 `PushResult` SHALL be a sealed type: `PushSucceeded`, `PushNeedsConfirmation`, `PushFailed` (the `SyncError` and the `PartialCleanup`), `PushCancelled` (the `PartialCleanup`) and `PushRejected`. EVERY exception, including one that is not a `StorageException`, SHALL become one of them (SL7.4). (Traces to: 10.4)
2.9 EVERY state and progress value SHALL be immutable.

### PU3. Order of the checks

**User story:** As a user, I want a push that cannot work to stop at once, before it reads or writes anything it should not.

3.1 `PushService` SHALL run these steps in this order and stop at the first failure: (1) resolve the game, its remote and its game folder (`resolveGame`, SL2.5), and take the lease; (2) read the device name, and fail with `deviceNameMissing` when there is none; (3) the overlap check (PU3.2); (4) scan the target folder (PU4); (5) open the remote and list the game folder (PU5); (6) return the confirmations (PU2.6); (7) the write steps of PU6 to PU7. (Traces to: the prompt of spec 4.2, 3.10)
3.2 WHEN the remote is a storage folder remote, THE check SHALL call `FolderReader.compare(target, remote folder)` before any other call on either folder. WHEN the relation `overlaps` (`same`, `aInsideB`, `bInsideA` or `unknown`), THE push SHALL fail with the error kind `foldersOverlap`, which names the relation, the game label and the remote name, and the push SHALL have read and written nothing. THE `unknown` relation SHALL be reported as "cannot tell", and SHALL stop the push (R3.11). WHEN the remote is a WebDAV remote, THE check SHALL be skipped, because a server cannot overlap a local folder. (Traces to: 3.10, 3.11)
3.3 WHEN the target folder is gone or its access was lost, THE push SHALL fail with `accessLost` and the reason, so the UI can mark the game as needing attention. NOTHING SHALL have been written on the remote. (Traces to: 3.7)
3.4 THE push SHALL NOT read the password before the first request that needs it (SL2.3).

### PU4. Scanning the target folder

**User story:** As a user, I want the progress bar to know the total from the start, and a folder that is too big to be refused before anything is uploaded.

4.1 THE scan SHALL read the target folder with `walk`, once, and SHALL keep a plan in memory: the folders (parents first) and the files with their sizes. IT SHALL NOT read file contents. (Traces to: 4.2, 4.8)
4.2 WHEN an entry has no size, THE scan SHALL ask `stat` for it. WHEN the size is still unknown, THE push SHALL fail with the kind `other` and a message that names the fix, because an upload needs its length (`RemoteStorage.upload`, `length`). No file SHALL be uploaded with a guessed length.
4.3 WHEN the target folder holds more than 100,000 files or is deeper than 64 levels, THE push SHALL fail with `tooLarge` before anything is written. (Traces to: 10.2)
4.4 THE plan SHALL hold the total number of files and bytes, and the folders that hold no file. THE scan SHALL honor the folder access rules for symbolic links (FA2.4): a link to a file is pushed as a file, and a link to a folder is not pushed. THE user guide SHALL say so.

### PU5. Name, warnings and collision

**User story:** As a user, I want to be asked before a push that looks like a mistake, and a snapshot that already exists to be left alone.

5.1 THE push time SHALL be read once from the clock after the game folder is listed, in UTC. THE snapshot name SHALL be `SnapshotName(pushTime, deviceName)`. (Traces to: 4.1)
5.2 WHEN the plan holds no file, THE push SHALL raise the warning `emptyTarget` (design D8: a target that holds only empty folders counts as empty). (Traces to: 4.5)
5.3 WHEN the newest snapshot in the game folder has a timestamp later than the push time, THE push SHALL raise the warning `clockBehind` with both times. THE listing SHALL come from `SnapshotListing.listIn` on the open remote handle, so the sort rule of R5.4 is the one the listing uses. WHEN no snapshot exists, or the game folder is missing, THERE SHALL be no warning. (Traces to: 4.6)
5.4 BOTH warnings SHALL be returned together, so the user decides once.
5.5 WHEN a listing error happens (including `basePathMissing`), THE push SHALL fail with that error and write nothing.
5.6 WHEN the listing holds a snapshot with the same name, THE push SHALL fail with `snapshotExists` and SHALL NOT overwrite it. WHEN `createFolder` of the partial folder finds that it exists already, THE push SHALL fail the same way and SHALL NOT delete that folder, because this push did not create it. (Traces to: 4.7)

### PU6. Upload

**User story:** As a user, I want every file copied byte for byte into a folder that does not look like a snapshot yet.

6.1 WHEN the game folder is missing on the remote, THE push SHALL create it (`createFolder`). A `StorageAlreadyExists` from that call SHALL be treated as success, because another device may have created it. THE push SHALL NOT create the base path. (Traces to: 4.3)
6.2 BEFORE the first write on the remote, THE push SHALL write the journal record of PU9.1. WHEN the journal write fails, THE push SHALL fail with nothing written on the remote.
6.3 THE push SHALL create `.partial-<snapshot name>` (`PartialSnapshot.folderNameFor`), then every folder of the plan, parents first, then upload every file to the same relative path below the partial folder. (Traces to: 4.2, 4.3)
6.4 THE push SHALL stream each file from `FolderReader.openRead` into `RemoteStorage.upload` with the length from the plan, and SHALL NOT hold a whole file in memory. It SHALL run at most 3 uploads at once (design D4). (Traces to: 10.1)
6.5 EACH `upload` SHALL be wrapped in `withRetry` with a fresh `openRead` stream inside the call (SL3.6). EACH `createFolder` SHALL be wrapped so that a `StorageAlreadyExists` after a repeat counts as success, and a `StorageAlreadyExists` on the first attempt inside the new partial folder also counts as success (design 6.3). THE bytes of a failed attempt SHALL be taken back from the progress.
6.6 WHEN a file is shorter or longer at upload than in the plan, THE push SHALL fail with `sourceChanged`, whatever error the remote adapter reports for the broken stream (design D10). (Traces to: 4.2)
6.7 THE first failure SHALL stop the other uploads. WHEN several failures happen, THE reported error SHALL be the first in this order: `sourceChanged`, a real error, cancel. (Same rule as SL5.5.)
6.8 THE push SHALL NOT write to the target folder, and SHALL NOT read it through anything but `FolderReader`. (Traces to: 4.10)

### PU7. Check and rename

**User story:** As a user, I want a snapshot to appear only when it is complete and matches what I sent.

7.1 AFTER every file is uploaded, THE push SHALL check the partial folder against the plan: it SHALL `list` every folder of the partial with `withRetry` and compare the names, the entry types and, where the listing gives a size, the sizes. A missing file, an extra entry, a wrong type or a wrong size SHALL fail the push with `verifyFailed`. The adapters already check each file after its `PUT` (WD7.4, R4.4); this step also finds files that went missing, and names that collided on a case-insensitive remote. (Traces to: 4.4)
7.2 ONLY after PU7.1 passed SHALL the push write the phase `renaming` to the journal and rename `.partial-<name>` to `<name>` in the game folder. A `StorageAlreadyExists` from `rename` SHALL fail the push with `snapshotExists` and clean up the partial. (Traces to: 4.3, 4.7, 4.9)
7.3 WHEN `rename` fails with `StorageNetworkError` after its retries, or with `StorageNotFound` after a repeat, THE push SHALL decide by `stat`: the final folder exists and the partial does not, so the rename worked; otherwise it failed. THE push SHALL NOT guess (SL3.6, WD7.2). (Traces to: 10.3)
7.4 THE push SHALL NOT rename a partial folder that the checks of PU7.1 did not pass, in any path of the code. (Traces to: 4.9)
7.5 ONCE `rename` has been sent, `cancel()` SHALL have no effect: the result SHALL be `PushSucceeded` (design D9).

### PU8. Failure and cancel

**User story:** As a user, I want a failed or cancelled push to clean up after itself and to tell me what it left behind.

8.1 WHEN a push fails or is cancelled after the partial folder was created by this push, THE push SHALL try to delete it and everything in it, with `withRetry`, with a fresh token (a cancelled token must not stop the cleanup), and with `StorageNotFound` counting as deleted. THE phase SHALL be `cleaningUp`. (Traces to: 4.9)
8.2 `PartialCleanup` SHALL say what happened: `notCreated`, `deleted`, or `failed` with the typed error. THE UI SHALL be able to tell the user "a partial snapshot stays on the remote" from it. (Traces to: 4.9, 10.4)
8.3 WHEN the cleanup succeeds, THE journal record SHALL be removed. WHEN it fails, THE record SHALL stay, so the startup recovery of PU9 tries again.
8.4 A cancel during the scan or the listing SHALL end the run with `PushCancelled(notCreated)` and write nothing.
8.5 THE push SHALL NOT delete any snapshot that it did not create, in any path. (Traces to: 4.7, 4.9)

### PU9. Interruption and startup recovery

**User story:** As a user, I want a push that the system killed to leave at most a partial snapshot, and the app to clean it up the next time it starts.

9.1 WHEN a push is about to write on the remote, THE journal SHALL get a record with the kind `push`, the game ID, the remote ID, the game folder name, the snapshot name, the phase `uploading` and the start time. BEFORE the rename it SHALL be updated to the phase `renaming`. WHEN the push ends and its cleanup is done, THE record SHALL be removed.
9.2 DESIGN section 7 SHALL give, for each step of a push, the state the remote is left in if the app dies at that step, and every row SHALL satisfy R10.6: no final snapshot folder that is incomplete, and at most one partial folder from this push. (Traces to: 10.6)
9.3 `StartupRecovery` SHALL read the journal, and for every record SHALL call the step registered for its kind. It SHALL take the lease of the game while it works, so no push starts on that game meanwhile. THE steps SHALL be registered by kind, so `pull` and `restore` add theirs without changing `StartupRecovery`. A record of a kind with no step SHALL stay in the journal and SHALL be logged once.
9.4 THE push step SHALL do this, with `withRetry`: (a) the game, or its remote, is gone from the configuration: drop the record; (b) open the remote; (c) the final snapshot folder exists and the partial does not, and the phase is `renaming`: the push worked; record it as the last push when that is newer than the recorded one, and drop the record; (d) the partial exists: delete it, then drop the record; (e) neither exists: drop the record; (f) both exist: change nothing, log an error, and keep the record; (g) the phase is `uploading` and the final folder exists: change nothing on the final folder, and go on as (d) or (e) for the partial. THE step SHALL NEVER delete a final snapshot folder. (Traces to: 10.6, 4.9)
9.5 WHEN the remote cannot be reached, or the password or the access is missing, THE record SHALL stay and the outcome SHALL be `deferred`, so the next start tries again. Recovery SHALL NOT block the start of the app, and SHALL NOT wait for the network for longer than the retry policy.
9.6 `StartupRecovery.run` SHALL return a report (one outcome per record: `cleaned`, `completed`, `dropped`, `deferred`, `needsAttention`) and SHALL never throw. `main.dart` SHALL start it after the configuration is loaded, without awaiting it.
9.7 A CLEAN-UP of partials that this journal does not know (older than 24 hours, from other devices or from before this spec) is `remote-retention` (R7.4) and SHALL NOT be done here.

### PU10. Result, record and log

**User story:** As a user, I want the game screen to know when I last pushed, and the log to show what the push did.

10.1 `PushSucceeded` SHALL hold the snapshot name, the number of files and bytes, the time it took, and whether the last push could be recorded. (Traces to: 4.8)
10.2 AFTER the rename, THE push SHALL set `Game.lastPush` through `ConfigRepository.update`, and SHALL remove its journal record. WHEN the game was deleted meanwhile, or the write fails, THE push SHALL still be a success, SHALL report `recorded: false`, and SHALL log a warning. (Traces to: 8.6)
10.3 THE engine SHALL add error kinds to `SyncError`: `operationBusy`, `foldersOverlap` (with the `FolderRelation`), `deviceNameMissing`, `snapshotExists`, `verifyFailed` and `sourceChanged`. EACH SHALL have a plain-language message that names the action (R10.4). NO message SHALL hold a password, a header, a URL, a folder locator or a file name (SL7.3), except the game label and remote name in the overlap message, which the user chose.
10.4 THE log SHALL get `push` entries (design 9): one `info` at the start, and one at the end (`info` for success, `warning` for cancel, `error` for failure, with the kind, the error type and the cleanup result). EACH repeat of a call is logged by `withRetry` (SL3.4). `push.recovery` SHALL write one entry per journal record. NO entry SHALL hold a password, a URL, a header, a folder locator, a file name or the game label. (Traces to: 10.5, 9.3)
10.5 `ui/providers.dart` SHALL declare `operationCoordinatorProvider`, `operationJournalProvider` (overridden in `main.dart` and tests), `pushServiceProvider` and `busyGamesProvider`. `main.dart` SHALL build the journal and the recovery and SHALL be the only file, with tests, that does.

### PU11. Tests

11.1 `FaultyRemoteStorage` (SL9.1) SHALL get the helpers that this spec needs: a hook called before and after every call, a copy of the state of its `FakeRemoteStorage` (`FakeTree.clone()`), and a rule that lets a call through only after a given number of bytes. `FakeFolderAccess` SHALL get a recording wrapper that fails the test on any write call.
11.2 UNIT tests SHALL cover: the coordinator; progress throttling, totals and the order of phases; every warning and their combination; `snapshotExists` for a final and for a partial (and that the partial of another push is not deleted); each check of PU3 in order (which call is the first on which folder); `tooLarge` by depth and count through lowered limits; unknown file size; `sourceChanged` for a shorter and a longer file, whatever the adapter reports; a network error on `upload`, `createFolder`, `list` of the check and `rename` (repeat, then success; repeat with an ambiguous reply decided by `stat`); each failure step of PU8 and its cleanup result, including a cleanup that itself fails; a cancel at every step; a cancel after the rename; that no write reaches the target folder; `verifyFailed` for a missing file, an extra entry, a wrong size and two names that collide by case; the journal record at each phase; the error mapping; the log entries and the leak check (SL8.3 style) for the password and the `Authorization` value.
11.3 A KILL test SHALL run a whole push and copy the remote and the journal before and after every remote call. FOR each copy it SHALL run `StartupRecovery` on a fresh engine, and check: no final snapshot folder that the push did not finish, no partial left after recovery when the remote is reachable, every snapshot that existed before is untouched, and `lastPush` is set only when the final folder exists. THE same test SHALL run with a remote that stays unreachable, and check that the record stays and the outcome is `deferred`. (Traces to: 10.6)
11.4 A test SHALL push 10,000 files (5 folders of 2,000, or 100 folders of 100) and check every file and size on the remote. IT SHALL run against `FakeRemoteStorage`, a storage folder on a temporary folder through `LocalFolderAccess`, and the CI WebDAV servers. (Traces to: 10.2)
11.5 A test SHALL cancel during an upload on a temporary folder and on the fake WebDAV server, and check the result `PushCancelled(deleted)`, no partial on the remote, no snapshot, an empty journal, and the target folder byte for byte as before. (Traces to: 4.8, 4.9)
11.6 A test SHALL push a file of at least 2 GiB through a generated stream (as `webdav-remote` did) and check that memory does not grow with the file size. (Traces to: 10.1)
11.7 INTEGRATION tests SHALL run the push against a storage folder remote on a temporary folder through `LocalFolderAccess` and `AppRemoteOpener`, with a target folder of nested, empty, spaced and non-ASCII names, and against the fake WebDAV server. A SERVER test SHALL run the same push tests against every server of the `webdav-compat` matrix, and the expectation SHALL come from the server profiles (WC2.3). THE Nextcloud entry MAY use fewer files, as in SL9.3.
11.8 A provider test SHALL check that `busyGamesProvider` follows the coordinator.
11.9 THE layer test, `flutter analyze --fatal-infos` and `dart format` SHALL pass.
