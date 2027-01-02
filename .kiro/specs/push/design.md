# Design: push

Section numbers here are referred to by `tasks.md`. Requirement IDs (PU1 to PU11) refer to `requirements.md`; "F", "FA", "WD", "WT", "WC" and "SL" refer to the earlier specs.

## 1. Project layout

```
lib/platform/
  folder_access.dart                     # + FolderReader (read-only part); FolderAccess implements it (D3)
lib/domain/
  operation_journal.dart                 # NEW: OperationJournal, JournalRecord (section 8.1)
  models/game.dart                       # + lastPush (section 10)
  models/last_push.dart                  # NEW: LastPush
lib/data/
  file_operation_journal.dart            # NEW: the journal as a file in the app data folder
  in_memory_operation_journal.dart       # NEW: for tests
  config_migrations.dart                 # + migrateV2ToV3; currentSchemaVersion 3
lib/engine/
  operations.dart                        # NEW: OperationKind, OperationCoordinator, OperationLease, OperationRun, OperationProgress (section 2)
  push_plan.dart                         # NEW: scanTarget, PushPlan (section 4)
  remote_ops.dart                        # NEW: createFolderOnce, renameChecked, deleteTree (section 6.3)
  push_upload.dart                       # NEW: the upload pool and the counting stream (section 6)
  push_verify.dart                       # NEW: verifyPartial (section 6.5)
  push.dart                              # NEW: PushService, PushResult, PushWarning, PartialCleanup (sections 3 to 7)
  recovery.dart                          # NEW: StartupRecovery, RecoveryStep, PushRecovery (section 8)
  sync_error.dart                        # + six kinds (section 9)
lib/ui/providers.dart                    # + operationCoordinatorProvider, operationJournalProvider, pushServiceProvider, busyGamesProvider
lib/main.dart                            # + journal override, StartupRecovery.run
test/
  architecture/layer_test.dart           # + FolderReader case
  domain/game_last_push_test.dart        # NEW (plus the migration case in the config tests)
  data/file_operation_journal_test.dart  # NEW
  engine/operations_test.dart            # NEW: coordinator, run, progress throttle
  engine/push_plan_test.dart             # NEW
  engine/remote_ops_test.dart            # NEW
  engine/push_test.dart                  # NEW: checks, warnings, upload, verify, rename, failure, cancel
  engine/push_kill_test.dart             # NEW: kill at every remote call, then recovery (section 11.3)
  engine/recovery_test.dart              # NEW
  engine/push_many_files_test.dart       # NEW: 10,000 files on FakeRemoteStorage
  adapters/push_folder_test.dart         # NEW: temporary folder through LocalFolderAccess
  adapters/push_webdav_test.dart         # NEW: fake WebDAV server: cancel, leak check, 2 GiB stream
  adapters/push_server_test.dart         # NEW: the compat matrix
  ui/push_providers_test.dart            # NEW
  fakes/faulty_remote_storage.dart       # + hooks, byte gates (section 11.1)
  fakes/fake_tree.dart                   # + clone()
  fakes/recording_folder_access.dart     # NEW: FolderAccess wrapper that records calls and fails on any write
docs/sync.md                             # NEW: what a push leaves behind at each step
.github/workflows/ci.yml                 # webdav-compat runs the new server test
```

Changed: `Game` (one optional field) and `schemaVersion` (2 to 3). `FolderAccess` keeps its methods. `RemoteStorage`, `SecretStore`, `RemoteOpener` and the two adapters are unchanged.

## 2. The operation model (`engine/operations.dart`)

```dart
enum OperationKind { push }                 // pull and restore join with their specs

final class OperationCoordinator {
  OperationLease? tryBegin(String gameId, OperationKind kind);   // null when busy
  OperationKind? kindOf(String gameId);
  Map<String, OperationKind> get busy;                            // current value
  Stream<Map<String, OperationKind>> get changes;                 // broadcast, emits after each change
}
final class OperationLease { void release(); }                    // idempotent

enum OperationPhase { scanning, preparing, uploading, verifying, finishing, cleaningUp }

final class OperationProgress {
  final OperationPhase phase;
  final int filesDone, filesTotal, bytesDone, bytesTotal;
}

final class OperationRun<R> {
  Stream<OperationProgress> get progress;   // broadcast
  OperationProgress get latest;
  Future<R> get result;                     // completes once, never with an error
  void cancel();
}
```

The coordinator is a map from game ID to kind. It has no lock file, because the app is one process. A second app process on the same config is not supported (`project-foundation` says the same for `config.json`).

`OperationRun` is built from a `Future<R> Function(OperationContext)`. The context holds the `CancelToken`, a `report(progress)` function and the clock. `report` throttles: it stores `latest` at once and adds to the stream only when the phase changed or 100 ms passed since the last add (the clock is a parameter, so tests run without real time). When the body ends, the run adds `latest` if it was held back, closes the stream, then completes `result`. The body is wrapped in `try`/`catch`; an exception that escapes the body (a bug) becomes `PushFailed(other)` in `PushService`, never an error on `result`.

Decision D11: the coordinator is in memory. Persisting "busy" would leave a game stuck after a crash, and the journal (section 8) is what survives a crash.

## 3. Choices

### 3.1 D1: one stateless `start`, confirmations by calling again

R4.5 and R4.6 need the user's answer before anything is written. Options: (a) a two-object flow (`prepare` returns a plan object, `plan.run(confirmed)`), (b) a callback `Future<bool> confirm(warning)` into the engine, (c) `start(..., confirmed)` that returns `PushNeedsConfirmation` when a warning is not confirmed. (b) is a UI call by another name, which the prompt forbids. (a) keeps a plan that goes stale while the user thinks: the target can change, a snapshot can appear, and the name's time is already taken. (c) repeats a scan and one list after the answer (a few requests, see below) and has one code path and no state between calls. (c) is chosen.

Cost of the repeat: the scan reads the folder tree once (no file contents) and the listing is one `list` call. On a 10,000-file target that is a few hundred milliseconds on a local disk. The UI shows nothing special for it: the progress phase is `scanning` again.

### 3.2 D2: a journal, not a scan of the remote

The startup recovery has to find a partial folder that a killed push left. Options: (a) at every start, list every game folder of every remote and delete `.partial-*` folders with this device's name; (b) do nothing and let `remote-retention` (R7.4) show partials older than 24 hours to the user; (c) keep a small local journal of pushes in progress, and at the next start clean exactly those.

(a) costs a request per game at every start, on a handheld that is often offline, and it can delete the partial of a live push from another install that uses the same device name (R1.2 does not make names unique). (b) leaves junk for at least a day and depends on the user. (c) is cheap (a file read), exact (it names the game, the remote and the folder) and safe (it deletes only what this device started). The price is one more local file. (c) is chosen, (b) stays as the fallback for what the journal does not know (PU9.7).

The journal is generic (a `kind` and a string map), because `pull` needs the same thing: a kill during the apply step (R5.11) must be found at the next start to restore the backup. `StartupRecovery` dispatches by kind, so `pull` adds a step.

### 3.3 D3: `FolderReader` makes R4.10 a compile-time fact

R4.10 ("SHALL NOT change the target folder during a push") could be enforced by a test that fails when a write call happens. That only shows the paths the test takes. A narrow interface makes it impossible to write the call at all. `FolderReader` has the six read methods of `FolderAccess`; `FolderAccess implements FolderReader`; `PushService` takes a `FolderReader`. Every implementation and fake of `FolderAccess` gets the supertype for free. The cost is one new interface in `platform` and no change to a method. The layer test enforces it (PU1.5): no file in `lib/engine/` may name `FolderAccess`, only `FolderReader`, so a write call cannot be added there without the test failing. A recording wrapper (`RecordingFolderAccess`) still runs in the push tests, because the engine is not the only code that holds a `FolderAccess`.

### 3.4 D4: 3 uploads at once

10,000 small files one by one cost about 10,000 round trips of `PUT` plus the size check (`PROPFIND`) of WD7.4. `snapshot-listing` measured 4 uploads at once: 26 s for 10,000 files on rclone, and 372 s for 2,000 files on Nextcloud (design 15 there). Three at once leaves one of the 4 connections per host (WD design 5.1) for the check and for `createFolder`. A large file is not split: two big files in parallel share the bandwidth, so the total time is the same. `PushLimits(parallelUploads: 3)` is a parameter, so tests can raise or lower it, and a later change needs no new code. Open point 14.4 is the Nextcloud rate.

### 3.5 D5: check the partial by listing, in addition to the adapter's per-file check

R4.4 says "after uploading each file, check that the size on the remote matches". The adapters do that (WD7.4 for WebDAV, and `StorageFolderRemote` from the file it wrote). Two things remain that a per-file check cannot see: a file that is not there at the end (another process deleted it, or two names collided on a case-insensitive remote and one `PUT` replaced the other) and an entry that should not be there. One `list` per folder of the partial shows both, at the price of one request per folder (100 requests for 10,000 files in 100 folders). The check compares names exactly. A server that rewrites names (Nextcloud's NFC form, WC3.2) fails the push with `verifyFailed` instead of leaving a snapshot whose names differ from the source; open point 14.5.

### 3.6 D6: recovery deletes a complete partial instead of finishing its rename

The phase `renaming` is written after the check of PU7.1, so a partial in that phase is complete. Renaming it at the next start would save a long upload. It is not done, for three reasons. The user may have pushed again, or the source may have changed since, so the snapshot would carry a time that no longer matches its content. Recovery runs without the user looking, and a snapshot that appears at start is a surprise (R4 says a push is a deliberate act). And "complete" rests on the journal alone. A wrong delete costs one upload; a wrong rename costs a snapshot that is not what the name says. The window between the check and the rename is a few requests long, so the saving is small.

### 3.7 D7: `lastPush` lives in `config.json`

`project-foundation` design section 2 left the last push time to this spec, with a schema bump. The alternative is a second file (`state.json`), which avoids a bump but splits the per-game data in two places and gives `pull` (R5.13), `remote-retention` and the UI two sources. `Game.lastPush` holds `{snapshot, at}`. `at` is the UTC time the rename finished, and `snapshot` is the name, so the game screen can show both "last push 14:31" and which snapshot it was. `pull` will add `lastPull` the same way.

### 3.8 D8: "empty" means "no file"

R4.5 says "when the target folder is empty". A folder tree of empty folders holds no save data, and pushing it would create a snapshot that a pull would then turn into an exact copy, deleting the files on the other device (R5.8). The warning protects against that, so it counts files, not entries. The user can still confirm.

### 3.9 D9: a cancel after the rename was sent is too late

Once `rename` is on the wire, the snapshot may exist. Reporting `PushCancelled` for a snapshot that now exists would be false, and deleting a finished snapshot the user asked to push would be worse. So the token is checked before the rename and not after: a cancel that arrives later is ignored and the result is `PushSucceeded`. The UI disables "Cancel" in the `finishing` phase.

### 3.10 D10: the engine checks the source length itself

`upload` throws `StorageOtherError` when the stream does not deliver exactly `length` bytes. A file that grows or shrinks during the push (a game still writing, a sync tool) hits that. But an adapter can map a stream error to another error (WebDAV maps any write error to `StorageNetworkError`, WD design 8.1, and that would be retried three times for nothing). The engine therefore wraps the stream of each file in a counter: it throws a private `_SourceChanged` when more than `length` bytes arrive, and when the stream ends with fewer it records the mismatch. After any failed `upload` the engine looks at its own flag first; when it is set, the push fails with `sourceChanged` and the retry loop stops (the wrapper throws an exception that `withRetry` does not retry, because it is not a `StorageNetworkError`).

### 3.11 D12: ambiguous repeats go through `stat`

`withRetry` repeats `StorageNetworkError` only. For `createFolder`, `rename` and `delete`, a repeat after a lost reply reports "exists" or "not found" (WD7.2). `engine/remote_ops.dart` holds three small functions that decide by `stat` (section 6.3). They are the only place that does this, so `remote-retention` (delete) and `pull` reuse them.

## 4. Scanning (`engine/push_plan.dart`)

```dart
final class PlannedFile { final RelPath path; final int size; }
final class PushPlan {
  final List<RelPath> folders;      // parents first
  final List<PlannedFile> files;
  final int totalBytes;
  bool get hasFiles => files.isNotEmpty;
}
Future<PushPlan> scanTarget(FolderReader target, FolderRef root, {PushLimits limits, CancelToken? cancel});
```

It reads `target.walk(root)`. A folder is yielded before its contents (FA5.1), so `folders` is already in parents-first order. The depth of an entry is `path.segments.length`. Past `maxDepth` (64) or `maxFiles` (100,000) the scan throws `_TooLarge`, which becomes `tooLarge` (PU4.3). A file with a null size goes through `target.stat`; a null again gives `SyncError` kind `other`, with the message "The app cannot read the size of a file in the game folder. Pick the folder again or use a different folder." The plan holds one small object per file. At the limit that is about 100,000 objects, a few megabytes; it is held for the length of the push because the upload and the check both need it. (SL5.8 kept counts only because a listing has no use for the entries; a push does.)

A walk error maps through `syncErrorOf`: `StorageAccessLost` gives `accessLost` with the reason (PU3.3). A `StorageNotFound` for the root is reported by the adapters as `StorageAccessLost` (FA design 6), so the game is marked as needing attention.

## 5. The service (`engine/push.dart`)

```dart
enum PushWarningKind { emptyTarget, clockBehind }
sealed class PushWarning { PushWarningKind get kind; }
final class EmptyTargetWarning extends PushWarning {}
final class ClockBehindWarning extends PushWarning { final SnapshotName newest; final DateTime pushTime; }

enum PartialCleanupState { notCreated, deleted, failed }
final class PartialCleanup { final PartialCleanupState state; final SyncError? error; }

sealed class PushResult
final class PushSucceeded        { SnapshotName snapshot; int files; int bytes; Duration took; bool recorded; }
final class PushNeedsConfirmation{ List<PushWarning> warnings; }
final class PushFailed           { SyncError error; PartialCleanup cleanup; }
final class PushCancelled        { PartialCleanup cleanup; }
final class PushRejected         { SyncError error; }      // busy; game, remote or device name missing; overlap

final class PushService {
  PushService({required RemoteOpener opener, required FolderReader target,
               required ConfigRepository config, required OperationJournal journal,
               required OperationCoordinator coordinator, required OperationLog log,
               SnapshotListing? listing, PushLimits limits, RetryPolicy policy,
               Wait? wait, DateTime Function()? now});

  OperationRun<PushResult> start(AppConfig config, String gameId,
      {Set<PushWarningKind> confirmed = const {}});
}
```

`PushRejected` holds the errors that end a push before anything is read on the target or the remote (PU2.7, PU3.1 steps 1 to 3). `PushFailed` is for errors once work has started. The split lets the UI show "busy" differently from a failure.

### 5.1 The flow

```
start(config, gameId, confirmed):
  lease = coordinator.tryBegin(gameId, push)        null -> PushRejected(operationBusy)
  try:
    t = resolveGame(config, gameId)                 error -> PushRejected(error)
    device = config.device.deviceName               null  -> PushRejected(deviceNameMissing)
    if t.remote is StorageFolderRemote:
       rel = target.compare(targetRef, remoteRef)   overlaps -> PushRejected(foldersOverlap(rel))
    report(scanning)
    plan = scanTarget(...)                          errors -> PushFailed(error, notCreated)
    handle = opener.open(t.remote)                  StorageException -> PushFailed(invalidRemote)
    try:
      listing = listing.listIn(handle.storage, t.gameFolder, cancel)
      ListingFailed -> PushFailed(error); ListingCancelled -> PushCancelled(notCreated)
      pushTime = now()
      name = SnapshotName(pushTime, device)
      if listing contains name.folderName -> PushFailed(snapshotExists, notCreated)   // before any question
      warnings = [ if !plan.hasFiles: EmptyTarget,
                   if newest(listing) != null && newest.timestamp > name.timestamp: ClockBehind ]
      unconfirmed = warnings.where(w => !confirmed.contains(w.kind))
      if unconfirmed.isNotEmpty -> PushNeedsConfirmation(warnings)        // nothing written
      return await _write(handle.storage, t, plan, name)                  // section 6 and 7
    finally handle.close()
  finally lease.release()
```

The whole body runs in a `try`/`catch` that maps a non-`StorageException` to `PushFailed(other)` and logs the type only (SL7.4).

`PushNeedsConfirmation` lists all warnings, not only the unconfirmed ones, so the UI can show one dialog. The comparison `newest.timestamp > name.timestamp` works on whole seconds because both are truncated. Equal timestamps give no warning: R4.6 says "newer".

## 6. Writing (`_write`)

```
_write(storage, target, plan, name):
  journal.put(JournalRecord(push, game, remote, folder, name, phase: uploading))      fail -> PushFailed(other), nothing written
  partial = gameFolder.child(PartialSnapshot.folderNameFor(name))
  created = false
  try:
    if listing said folderMissing: createFolderOnce(gameFolder, tolerateExists: true)
    report(preparing)
    createFolderOnce(partial, tolerateExists: false)  AlreadyExists -> snapshotExists   // not ours, created stays false
    created = true
    for f in plan.folders: createFolderOnce(partial/f, tolerateExists: true)
    report(uploading)
    uploadAll(plan.files)                              // section 6.2
    report(verifying)
    verifyPartial(storage, partial, plan)              // section 6.5
    cancel.throwIfCancelled()                          // the last place a cancel counts (D9)
    report(finishing)
    journal.update(phase: renaming)
    renameChecked(partial, gameFolder/name)
    record lastPush; journal.remove
    return PushSucceeded
  catch e:
    created? cleanup = deleteTree(partial) with a fresh token   (report(cleaningUp))
    journal.remove only when cleanup is deleted or notCreated
    return e is cancel ? PushCancelled(cleanup) : PushFailed(syncErrorOf(e), cleanup)
```

A `StorageAlreadyExists` for the partial folder on the first attempt happens when another push of the same device name in the same second made it. The push does not delete it (`created` is false, PU5.6), and the journal record it wrote is removed, since the partial is not its own.

The journal record is written before `createFolder` of the game folder, because a kill after that call leaves an empty game folder only, which is harmless, but a kill between `createFolder(partial)` and a later journal write would leave a partial nobody knows about. One write before the first remote write covers both.

### 6.1 Progress

`files`/`bytes` counters live in the run. `filesDone` counts files whose `upload` returned. `bytesDone` is the bytes of finished files plus, for each file in flight, the last `onProgress` value of its current attempt; a retry sets that file's value back to 0 (PU6.5). The total never changes after the scan. `report` is called from `onProgress`, so the throttle of section 2 bounds the rate.

### 6.2 The upload pool (`engine/push_upload.dart`)

Up to `parallelUploads` workers take the next file from the plan. Each worker runs:

```
await withRetry('push.upload', () async {
  progress[file] = 0;
  final counter = _CountingSource(target.openRead(root, file.path), file.size);   // fresh stream per attempt
  try { await storage.upload(dest, counter.stream, length: file.size, onProgress: ..., cancel: stop) }
  catch (e) { if (counter.changed) throw _SourceChanged(); rethrow; }
  if (counter.changed) throw _SourceChanged();       // the adapter swallowed it
});
```

`stop` is a token that is cancelled by the user's cancel and by the first failed worker. `_CountingSource` wraps the stream with `map` (not an `async*` wrapper, so a cancel reaches the source; see WD 8.1): it throws on a chunk that takes the total past `size` and, when the source is done, sets `changed` if the total is below `size`. The error precedence of PU6.7 is applied when the workers have ended: `_SourceChanged`, then any other error, then cancel. `_SourceChanged` is not a `StorageException`, so `withRetry` rethrows it at once.

### 6.3 Ambiguous repeats (`engine/remote_ops.dart`)

```dart
/// createFolder that a lost reply cannot break.
Future<void> createFolderOnce(RemoteStorage s, RelPath p, {required bool tolerateExists, ...retry});
/// rename whose outcome is decided by stat after a doubtful reply.
Future<void> renameChecked(RemoteStorage s, RelPath from, RelPath to, ...retry);
/// delete of a folder tree that counts "not found" as done.
Future<void> deleteTree(RemoteStorage s, RelPath p, ...retry);
```

`createFolderOnce` counts its own attempts (`withRetry` is given a closure that knows if this is a repeat). On a repeat, `StorageAlreadyExists` means the first attempt worked: success. On the first attempt, it is success when `tolerateExists` is true (inside the fresh partial, or the game folder another device made), and is rethrown when false (the partial folder, PU5.6).

`renameChecked` runs `rename` under `withRetry`. On `StorageNotFound` after a repeat, or on `StorageNetworkError` after the last repeat, it calls `stat(to)` and `stat(from)`: `to` exists and `from` does not means done; otherwise the original error is rethrown (so a real network failure still fails the push). `StorageAlreadyExists` is rethrown as is (PU7.2). If the `stat` itself fails with a network error, the original error stands, and the partial is cleaned up by the failure path.

`deleteTree` treats `StorageNotFound` as done, because the goal is "it is gone".

### 6.4 Why the game folder is created only when the listing said it is missing

`listIn` returns `NoSnapshots(folderMissing)` only after `stat(root)` found the base path (SL4.7), so `createFolder(gameFolder)` has an existing parent. An empty game folder (`empty`) or a game folder with snapshots already exists. A concurrent creation by another device gives `StorageAlreadyExists`, which is tolerated.

### 6.5 Verification (`engine/push_verify.dart`)

The plan gives, for each folder (the root of the partial and every planned folder), the expected children: name, type, size. `verifyPartial` lists each folder with `withRetry`, at most 3 at once, and compares. Rules:

- a name in the plan and not in the listing: missing;
- a name in the listing and not in the plan: extra (no server of the matrix adds entries of its own);
- a type that differs: wrong type;
- a size that differs, when the listing has one: wrong size.

One known difference: nginx leaves dot names out of listings, so a user file named `.keep` would be reported missing there. nginx is "not usable" in the compatibility table (WC3.14), and the server test takes its expectation from `ServerProfile.listedName`.

The first difference ends the check with `verifyFailed`; its message names the count ("3 files are missing on the remote", "a file has a different size") and never a name or path (PU10.3). The details go to the log as counts.

## 7. What the remote holds if the app dies (R10.6, PU9.2)

"Dies" means the process is killed or the device sleeps and the app never runs again in that push. The column "Remote" is the state at the moment of the death; "After recovery" is after `StartupRecovery` ran with the remote reachable.

| Step | Journal | Remote | After recovery |
|---|---|---|---|
| 1. Overlap check, scan, listing, warnings | none | unchanged | unchanged |
| 2. Journal write | record or none | unchanged | record with no partial: dropped |
| 3. `createFolder` of the game folder (first push only) | `uploading` | an empty game folder | the empty game folder stays (it is valid: listing says `empty`) |
| 4. `createFolder` of the partial | `uploading` | an empty `.partial-<name>`, or nothing | partial deleted, record dropped |
| 5. Folders and uploads | `uploading` | `.partial-<name>` with a subset of the files, maybe one file cut short | partial deleted |
| 6. Check | `uploading` | complete `.partial-<name>` | partial deleted |
| 7. Journal update to `renaming` | `uploading` or `renaming` | complete `.partial-<name>` | partial deleted |
| 8. `rename` on the wire | `renaming` | `.partial-<name>` (not done) or `<name>` (done), and never both on a server whose MOVE is atomic | partial deleted, or (final only) recorded as pushed |
| 9. After the rename: `lastPush`, journal removal | `renaming` or none | `<name>` complete | recorded as pushed when newer, record dropped |
| 10. Cleanup after a failure or cancel | `uploading` | a partial, being deleted | partial deleted |

No row leaves a final folder that is incomplete, on a server whose `MOVE` of a folder is atomic (every server of the compatibility matrix renames within one file system). Open point 14.2 covers a server that copies and deletes. A push never writes into a final snapshot folder, and never touches one that existed before, so rows 1 to 10 cannot damage an older snapshot. A partial that the journal does not know (a killed older version, another device's) is left for `remote-retention` (R7.4) and is ignored by listing and pull (R5.3).

When the journal itself is lost (the app data folder is wiped while a partial exists), the partial stays until R7.4's cleanup. This is the fallback of D2.

## 8. Journal and recovery

### 8.1 The journal (`domain/operation_journal.dart`, `data/file_operation_journal.dart`)

```dart
final class JournalRecord {
  final String id;                      // random, for update and remove
  final String kind;                    // 'push'; pull adds its own
  final String gameId;
  final DateTime started;               // UTC
  final Map<String, String> fields;     // push: remoteId, folder, snapshot, phase
}
abstract interface class OperationJournal {
  Future<void> put(JournalRecord r);                 // throws on failure
  Future<void> update(String id, Map<String, String> fields);
  Future<void> remove(String id);                    // never throws
  Future<List<JournalRecord>> readAll();             // never throws; skips records it cannot read
}
```

`FileOperationJournal` keeps `operations.journal` in the app data folder (the folder of the log and config, which survives updates, R11.4) and writes it the way `JsonConfigRepository` does: a temporary file, flushed, renamed over the real one, all in an `AsyncQueue`. The file is a JSON list. It holds at most a few records, because only running or failed operations are in it. A file that does not parse is renamed to `operations.journal.corrupt` and read as empty; recovery then falls back on D2's fallback. The record holds IDs, the game folder name, the snapshot name and the phase, and no secret, URL, locator, label or file name (PU1.3).

`put` and `update` throw on a failed write so the push can stop before writing on the remote (PU6.2). A failed `update` to `renaming` also fails the push, which then cleans up.

### 8.2 Startup recovery (`engine/recovery.dart`)

```dart
abstract interface class RecoveryStep {
  String get kind;
  Future<RecoveryOutcome> recover(JournalRecord record, AppConfig config, CancelToken? cancel);
}
enum RecoveryOutcome { cleaned, completed, dropped, deferred, needsAttention }
final class RecoveryReport { final Map<String, RecoveryOutcome> byRecordId; }

final class StartupRecovery {
  StartupRecovery({required OperationJournal journal, required OperationCoordinator coordinator,
                   required List<RecoveryStep> steps, required OperationLog log});
  Future<RecoveryReport> run(AppConfig config);       // never throws
}
```

For each record: find the step by `kind` (none: log once, leave the record); take the lease of the game (`tryBegin`; none: the outcome is `deferred`, because a push is already on that game, which cannot be, but a later kind can); call the step; remove the record unless the outcome is `deferred` or `needsAttention`; release the lease; write one `push.recovery` log entry. An exception inside a step gives `deferred` and a log entry with the type.

`PushRecovery` is the step of PU9.4. It resolves the game and remote by the IDs in the record (not by the label, which may have changed), opens the remote, and for `.partial-<name>` and `<name>` in the game folder (the folder name in the record) runs two `stat` calls under `withRetry`, then acts as the table of PU9.4. The delete is `deleteTree`. Case (c) sets `Game.lastPush` through `ConfigRepository.update` only when the current `lastPush` is older than the snapshot's name, so recovery cannot move the record back.

`StorageTrustRequired`, `StorageAuthFailed` and `StorageAccessLost` from the remote give `deferred`: the user has to fix them in the UI first, and the next start tries again. A `deferred` record may wait for a long time (a remote that was deleted from the config is case (a), dropped; a remote that is down for a month stays). The record is tiny, so that is accepted.

### 8.3 Starting recovery

`main.dart` loads the config (as it does now), builds the coordinator, the journal, the steps and `StartupRecovery`, and calls `unawaited(recovery.run(config))` after `runApp`. The UI does not wait for it. A game whose record is being recovered is busy in the coordinator, so the UI shows it as busy and a push on it is `PushRejected(operationBusy)` until recovery ends (seconds, or the retry policy's 7 s when the network is down).

## 9. Errors and log

New kinds in `SyncErrorKind` (SL7.2 said "at least"): `operationBusy`, `foldersOverlap`, `deviceNameMissing`, `snapshotExists`, `verifyFailed`, `sourceChanged`. `SyncError` gets an optional `overlap` (a `FolderRelation`) for `foldersOverlap`. The existing kinds keep their mapping; `tooLarge` gets a second message for a target folder.

| Situation | Kind | Message |
|---|---|---|
| another operation on this game | `operationBusy` | "Another operation is running for this game. Wait until it ends." |
| overlap, relation `same` | `foldersOverlap` | "The target folder of "<label>" is the same folder as the storage folder remote "<remote name>". Pick different folders." |
| `aInsideB` (target inside the remote) | `foldersOverlap` | "The target folder of "<label>" is inside the storage folder remote "<remote name>". Pick different folders." |
| `bInsideA` (remote inside the target) | `foldersOverlap` | "The storage folder remote "<remote name>" is inside the target folder of "<label>". Pick different folders." |
| `unknown` | `foldersOverlap` | "The app cannot tell if the target folder of "<label>" and the storage folder remote "<remote name>" are separate. Pick folders on different drives, or pick them again." |
| no device name | `deviceNameMissing` | "This device has no name yet. Set a device name in the settings." |
| name exists | `snapshotExists` | "A snapshot with this name exists already. Wait a second and push again." |
| check failed | `verifyFailed` | "The remote does not hold what was sent (<count> files missing, different or extra). Nothing was saved. Try again; if it repeats, check the free space and the server." |
| source changed | `sourceChanged` | "A file in the target folder changed during the push. Close the game or the tool that writes it, and push again." |
| target too big | `tooLarge` | "The target folder has more than 100,000 files or 64 folder levels, which the app cannot push." |
| size unknown | `other` | "The app cannot read the size of a file in the target folder. Pick the folder again." |
| journal write fails | `other` | "The app cannot write its own data folder. Free some space on this device and try again." |

The overlap message names the label and the remote name because R3.10 says to tell the user which folders overlap, and both are the user's words. It holds no locator (a tree URI is unreadable and a path may name the user's home). The log never holds either.

Log operations:

| Operation | Level | Fields |
|---|---|---|
| `push` | info at start (after the warnings are confirmed) | `game`, `folder`, `remote` (`webdav`/`storageFolder`), `files`, `bytes`, `snapshot` |
| `push` | info at success | `game`, `snapshot`, `files`, `bytes`, `ms`, `recorded` |
| `push` | warning at cancel | `game`, `snapshot`, `cleanup` |
| `push` | error at failure | `game`, `snapshot`, `kind`, `error` (type), `cleanup` |
| `push.confirm` | info | `game`, `warnings` (names) |
| `push.recovery` | info, or warning for `deferred` and error for `needsAttention` | `game`, `snapshot`, `phase`, `outcome` |
| `engine.retry` | warning | written by `withRetry` |

A push writes 2 entries (about 300 bytes) plus repeats; the 1 MB log is not stressed. No entry holds a file name, so a 10,000-file push does not grow the log.

## 10. Persisted data

```dart
final class LastPush { final SnapshotName snapshot; final DateTime at; }   // at: UTC, end of the rename
```

`Game.lastPush` is serialized as `{"snapshot": "<folder name>", "at": "<ISO 8601 UTC>"}` or null. `Game.copyWith` gets a `lastPush` parameter; `Game.fromJson` reads it and throws `FormatException` on a malformed value, as the other fields do. `migrateV2ToV3` adds `lastPush: null` to each game that lacks the key and keeps every other key. `currentSchemaVersion` becomes 3, and the existing config tests that compare a version number move with it. Setting `lastPush` is `ConfigRepository.update((c) => c.copyWith(games: ...))`, which is already serialized and atomic.

## 11. Wiring (`ui/providers.dart`, `main.dart`)

```dart
final operationCoordinatorProvider = Provider<OperationCoordinator>((ref) => OperationCoordinator());
final operationJournalProvider     = Provider<OperationJournal>((ref) => throw UnimplementedError(...));   // overridden
final pushServiceProvider          = Provider<PushService>((ref) => PushService(
    opener: ref.watch(remoteOpenerProvider), target: ref.watch(folderAccessProvider), ... ));
final busyGamesProvider            = StreamProvider<Map<String, OperationKind>>(...);   // coordinator.changes, seeded with busy
```

`folderAccessProvider` holds a `FolderAccess`, which is a `FolderReader`, so it goes to `PushService` without a cast. No screen calls the service yet; `sync-ui` does. `main.dart` also hands the same `OperationCoordinator` to `StartupRecovery`, so it overrides `operationCoordinatorProvider` with the instance it built.

## 12. Tests

### 12.1 Fakes

- `FaultyRemoteStorage` gets `onCall(before, after)` hooks (PU11.1), a `cutUpload(path, afterBytes:, error:)` rule for `upload` (the inner storage gets the first `n` bytes and then the error from the stream), and `FakeTree.clone()` with `FakeRemoteStorage(tree:)`, which the kill test uses to copy and restore a remote.
- `RecordingFolderAccess` wraps a `FakeFolderAccess`, records every call, and throws `TestFailure` on `openWrite`, `createFolder`, `rename` and `delete`.
- `InMemoryOperationJournal` with a "fail the next write" switch.

### 12.2 The kill test (PU11.3)

One push of a small tree (2 folders, 5 files, one empty folder) runs against `FaultyRemoteStorage` with a hook that copies the remote and the journal before and after every call. With about 30 calls, that gives about 60 states. For each state the test builds a fresh `FakeRemoteStorage` from the copy and a fresh journal, runs `StartupRecovery` with `PushRecovery`, and checks:

1. every snapshot that existed before the push is present and equal;
2. the final folder `<name>` exists only if the copy was taken after the rename call began, and then it holds exactly the plan's files;
3. no `.partial-*` folder remains;
4. the journal is empty;
5. `lastPush` is set if and only if the final folder exists.

A second loop runs recovery with a remote whose every call throws `StorageNetworkError` and checks `deferred`, the record still present, and the remote unchanged. A third runs recovery twice and checks that the second changes nothing.

### 12.3 Push tests

`push_test.dart` groups: the check order (`RecordingFolderAccess` and `FaultyRemoteStorage` call logs show `compare` first, and no `list` on the remote when the overlap fails); the four overlap relations; access lost on the target; the warnings alone and together, and `confirmed`; a name collision; a partial collision that is not deleted; the happy path (names, bytes, empty folder, a file at depth, a 0-byte file, unicode and spaces); progress (totals at the start, monotone bytes, a retry taking bytes back, the throttle with a fake clock); each failure point with the cleanup result; a cleanup that fails, and the record that stays; cancel at each step; a cancel after the rename; `sourceChanged` with an adapter that reports `StorageNetworkError` for a broken stream (the engine still says `sourceChanged` and does not repeat); the parallel limit (`maxInFlight` is 3); `lastPush` set, and not set when the game was deleted; the leak check.

### 12.4 Integration and server tests

- `push_folder_test.dart`: a target of real files on a temporary folder, including nested and empty folders, a symbolic link to a file (pushed) and to a folder (not pushed), names with spaces and Unicode; the remote is a storage folder on another temporary folder; a cancel mid-upload (a 192 MiB sparse file; the test cancels from the progress stream once 8 MiB were sent); 10,000 files; the target is byte-for-byte unchanged (a tree hash before and after) and no file in it has a new modification time.
- `push_webdav_test.dart`: the same through `FakeWebDavServer`: a 401, a full disk (the server answers 507 after half of a `PUT`, WD7.7), a dropped connection (`CuttingProxy`, WD14.5), a cancel that leaves no partial, the leak check over the log and every `SyncError.message`, and the 2 GiB generated stream with the memory check of WD14.4.
- `push_server_test.dart` (skipped without `WEBDAV_TEST_URL`, as `snapshot_listing_server_test.dart`): a fresh base folder; a push of a small tree with the check of names and sizes through a second `list`; a collision; a cancel; a 10,000-file push (5 folders of 2,000, 3 uploads at once) with the time printed; a wrong password last. The Nextcloud entry uses 2,000 files (`PUSH_FILES=400` as in `ci.yml`) unless its time allows more. The time limit of each `webdav-compat` entry stays 30 minutes (WC8.4); design 13 records the measured times.

## 13. Decisions, short list

D1 stateless `start` and confirmation by calling again. D2 journal. D3 `FolderReader`. D4 three uploads at once. D5 check by listing. D6 recovery deletes a complete partial. D7 `lastPush` in `config.json`. D8 "empty" means no file. D9 cancel is too late after the rename was sent. D10 the engine checks the source length. D11 the coordinator is in memory. D12 ambiguous repeats go through `stat`. Reasons are in sections 3 and 2.

## 14. Open points and risks

1. **Retry of a big file.** A 4 GB upload that fails at 3.9 GB is restarted from byte 0, up to 3 times, with the waits of `RetryPolicy`. WebDAV has no standard resume. A user on a bad link could wait for hours before the push fails. Not changed here; `PushLimits` could get a policy for large files if the compatibility runs show the need.
2. **Non-atomic `MOVE`.** On a server whose folder `MOVE` is a copy and a delete (some object-storage backends behind Nextcloud), a kill during the rename could leave a final folder that is incomplete, next to the partial. Every server of the matrix renames in one file system. Recovery case (f) changes nothing and reports `needsAttention`, so the user sees it; it does not delete a final folder. Confirm this is the behavior you want.
3. **Android in the background.** Android can stop an app that is not in the foreground during a long upload. R10.6 is met (the remote holds a partial), but the user would have to push again. A foreground service belongs to `android-release` or `ui-shell`. Until then the UI should keep the screen on during a push.
4. **Nextcloud speed.** The listing spec measured 372 s for 2,000 files, so 10,000 files would take about 30 minutes, the whole CI limit. The server test uses 2,000 files there. A real user with a Nextcloud remote and many small files will wait. Uploading a zip is excluded by the remote layout (a snapshot is a folder of files, section 4 of the requirements).
5. **Names that the server rewrites.** The check of D5 compares names exactly, so a server that stores names in another Unicode form fails the push with `verifyFailed`. `webdav-compat` found that Nextcloud echoes paths unchanged, so the CI servers pass. If a user's server rewrites names, the push fails instead of storing a snapshot that differs from its source. Relaxing the check would need a Unicode normalization that Dart's core does not have.
6. **Symbolic links to folders** are not pushed (FA2.4). A game that keeps its saves behind one gets a snapshot without them. The guide says so; the UI may want to warn.
7. **Two installs with one device name** can make the same snapshot name in the same second. PU5.6 fails the push and deletes nothing, but R1.2 does not forbid the same name on two devices.
8. **The push time.** It is read after the listing, so the time in the name is the time the write starts, not the time the user tapped. With a slow listing that is seconds later; the name only needs to sort.
9. **Only files are counted as non-empty (D8).** A target with only empty folders asks for a confirmation. If you want a different rule, PU5.2 and D8 change.
10. **Retention** (`remote-retention`) runs after a successful push and needs the game's lease. It will add one step in `_write` after the record of `lastPush`, before the lease is released; the result type gets a field then.

## 15. Results of the build

Authoring sandbox: Flutter 3.50.4, Dart 3.14.4, `rclone` 1.68.2. Docker is not available there, so Apache, nginx and Nextcloud run on CI only. `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and the whole `flutter test` (1,970 passed, 61 skipped, the skips being the root-user, real-server and `RUN_LARGE` tests) are clean.

Differences from the design above:

- The collision check (`snapshotExists`) runs right after the listing and before the warnings, so the user is not asked a question about a push that cannot happen (section 5.1).
- `FaultyRemoteStorage` has `cutUpload` and an `onCall` hook, and no byte gate. A gate inside an upload stream would hang a fake that does not watch its token. The cancel tests cancel from the progress stream or at a held call instead (section 12.1).
- A folder of the plan that cannot be listed because a file took its place (`StorageOtherError`) counts as one difference in the check of section 6.5.
- `PushRejected` holds the overlap, the missing game, remote and device name, and busy. A lost target folder or a too large target is `PushFailed`, as the design says.

Measured:

| What | Where | Result |
|---|---|---|
| 10,000 files, 100 folders | `FakeRemoteStorage` | about 1 s |
| 10,000 files, 100 folders | temporary folders through `LocalFolderAccess` | 8 s |
| 10,000 files, 100 folders | rclone 1.68.2 over HTTPS, 3 uploads at once | 22 s |
| one 2 GiB file | fake WebDAV server, discarding uploads | 58 s, resident memory grew by 37 MiB |
| kill test | 2 scenarios, a kill before and after every remote call | no partial, no record and no incomplete snapshot after recovery |

Push times on the CI runners (run `53248186062`, commit `1da4052`; every job passed, the longest entry, Nextcloud, took 16 minutes of its 30):

| Server | Files | Push |
|---|---|---|
| rclone | 10,000 | 37 s (22 s in the sandbox) |
| Apache | 10,000 | 49 s |
| nginx | 10,000 | 23 s |
| Nextcloud | 2,000 (fallback) | 450 s |

Nextcloud's 450 s for 2,000 files is about 4.4 files a second, against 372 s for the same count in the listing spec's upload (which has no check pass). A 10,000-file push there would take about 37 minutes, so open point 4 stands: the CI entry pushes 2,000. Open points 1 and 2 are not settled by these runs (no server cuts a connection in the matrix run and none moves a folder by copying); point 5 is settled for the four servers: the check of names passed on every one of them, Nextcloud included.
