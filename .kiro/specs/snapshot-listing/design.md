# Design: snapshot-listing

Section numbers here are referred to by `tasks.md`. Requirement IDs (SL1 to SL9) refer to `requirements.md`; "F", "FA", "WD", "WT" and "WC" refer to the earlier specs.

## 1. Project layout

```
lib/engine/                              # NEW layer: domain + platform only, pure Dart (D1)
  sync_error.dart                        # SyncError, SyncErrorKind, mapping from StorageException (section 9)
  retry.dart                             # RetryPolicy, withRetry (section 5)
  game_target.dart                       # resolveGame: game, remote, game folder path (section 4.2)
  game_folder.dart                       # classifyGameFolder: snapshots, partials, ignored (section 6.1)
  snapshot_listing.dart                  # SnapshotListing: list, listIn, watch (sections 6 to 8)
  snapshot_details.dart                  # the walk for file count and size (section 7)
lib/platform/
  remote_opener.dart                     # NEW: RemoteOpener, RemoteHandle (section 4.1)
lib/adapters/
  remote_services.dart                   # NEW: AppRemoteOpener, the switch over Remote (section 4.1)
lib/ui/providers.dart                    # + remoteOpenerProvider, snapshotListingProvider, snapshotListProvider (section 11)
lib/main.dart                            # + overrides remoteOpenerProvider
test/
  architecture/layer_test.dart           # + engine layer
  engine/retry_test.dart                 # NEW
  engine/game_target_test.dart           # NEW
  engine/game_folder_test.dart           # NEW: look-alike names table (section 12.2)
  engine/sync_error_test.dart            # NEW
  engine/snapshot_listing_test.dart      # NEW: results, states, log entries
  engine/snapshot_details_test.dart      # NEW: walk outcomes, limits, cancel, concurrency
  engine/many_files_test.dart            # NEW: 10,000 files on FakeRemoteStorage (SL9.3)
  adapters/remote_opener_test.dart       # NEW
  adapters/snapshot_listing_folder_test.dart   # NEW: temporary folder through LocalFolderAccess, incl. 10,000 files
  adapters/snapshot_listing_webdav_test.dart   # NEW: fake WebDAV server, password leak check
  adapters/snapshot_listing_server_test.dart   # NEW: real servers of the webdav-compat matrix
  ui/snapshot_list_provider_test.dart    # NEW: dispose cancels
  fakes/faulty_remote_storage.dart       # NEW: failure injection, holds, call counts (section 12.1)
  fakes/snapshot_trees.dart              # NEW: builders for game folders with snapshots and look-alikes
.github/workflows/ci.yml                 # webdav-compat runs the new server test
```

No change to `RemoteStorage`, `FolderAccess`, `SecretStore`, the models or `config.json`.

## 2. The engine layer

`lib/engine/` holds the sync engine. Rule: imports `domain`, `platform` and `engine`; no `dart:io`, no `dart:ui`, no Flutter (SL1.1). `ui` may import it; `domain`, `platform`, `data` and `adapters` may not. The layer test gets the new entry in `_allowedLayers`, `engine` in `_pureLayers` and `_noFlutterLayers`, and `engine` added to the set allowed for `ui`.

Later engine specs (`push`, `remote-retention`, `pull`, `backup-restore`) add files here. They reuse `SyncError`, `withRetry`, `resolveGame`, `classifyGameFolder` and `SnapshotListing.listIn`.

## 3. Choices

### 3.1 Decision D1: a new `engine` layer

Options: put the engine in `domain` (it is pure Dart), in `ui` (next to the providers), or in a new layer. `domain` must not import `platform` (the layer rule), and the engine needs `RemoteStorage`. `ui` may import `data` and Flutter, so nothing would stop engine code from depending on them, and tests would need Flutter. A new layer keeps the engine testable with fakes alone and makes the "only the two interfaces" rule of the spec prompts a test failure instead of a review comment.

### 3.2 Decision D2: the opener is an interface in `platform`, built in `adapters`

The engine must turn a `Remote` into a `RemoteStorage`, but the two implementations live in `adapters`, which the engine may not import. `RemoteOpener` in `platform` is the seam; `AppRemoteOpener` in `adapters` is the only implementation, and `main.dart` builds it. Tests give the engine an opener that returns `FakeRemoteStorage` or `FaultyRemoteStorage`.

A handle with `close()` is returned instead of a bare `RemoteStorage`, because `WebDavStorage` holds an `HttpClient` pool. The engine opens one handle per listing (shared by the list and the details) and closes it in `finally`. A cache of open storages per remote was considered and left out: a listing opens one handle and makes many requests on it, so the pool already does its job, and a cache would need invalidation when the user edits the remote.

### 3.3 Decision D3: 4 attempts, waiting 1 s, 2 s and 4 s

R10.3 says "retry it up to 3 times", which is 3 repeats after the first attempt. The spec prompt says "3 attempts". This design follows `docs/requirements.md`, the source of truth: 4 attempts in all. The doubling delays give a server that restarts or a Wi-Fi that reconnects 7 s in all, and keep a listing against a server that refuses connections under 10 s. No jitter: one device talks to one server, so there is no herd of clients to spread out.

The policy is a value (`RetryPolicy(delays: [...])`), so `push` can choose other delays for large uploads if it needs to, without a second helper. Open point 14.1 asks the user to confirm the count.

### 3.4 Decision D4: retry per call, no retrying `RemoteStorage` wrapper

A wrapper that retries every method of `RemoteStorage` looks simpler for callers, but it would retry `createFolder`, `rename` and `delete`, whose repeats can report "exists" or "not found" after a first attempt that worked (WD design 7.2). It would also retry `upload` with a stream that was already read. A helper that the caller puts around each call makes the caller decide, and lets the caller build a fresh stream per attempt. `download` is not wrapped in this spec: a download that fails after some bytes were consumed cannot simply be repeated, and `pull` decides how to handle it.

### 3.5 Decision D5: details always load after the list

R5.1 and the assumption in section 7 of `docs/requirements.md` allow loading the counts after the list "when that is slow". Deciding when it is slow needs a guess (remote type, a time budget). Always loading after the list is one code path: on a storage folder the details arrive a few milliseconds after the list, so the user sees no difference, and on slow WebDAV the list is usable at once. The UI shows a placeholder for `pending` details.

### 3.6 Decision D6: the details stop at the first failure

When the walk of one snapshot fails with a network, authentication, trust or access error, the next snapshots would almost always fail the same way, each after the full retry wait (7 s). Stopping at the first failure gives one clear error and no further waiting. `StorageNotFound` (the snapshot was deleted by another device) and `tooLarge` concern only one snapshot, so the walk goes on after them. The user can refresh the list to try again.

### 3.7 Decision D7: a stream of immutable states, and an auto-dispose provider

The UI needs to observe the list and the details as they arrive, and leaving the screen must stop the work. A single-subscription `Stream<SnapshotListState>` is pure Dart, so the engine stays free of Flutter, and cancelling the subscription is the cancel signal. Riverpod's auto-dispose `StreamProvider` cancels its subscription when the last listener goes away, which gives "cancel when the user leaves the list" with no extra code in the screen. `ChangeNotifier` or `ValueListenable` were not chosen because they come from Flutter.

Each state is a new immutable object, so the UI can compare states and Riverpod rebuilds only on change. The stream emits once per snapshot whose details change (at most the number of snapshots plus two events), so no throttling is needed.

### 3.8 Decision D8: a missing game folder is checked against the base path

A game with no pushes yet has no folder on the remote, and R5.5 wants "no snapshots" for it. But WebDAV answers 404 for the game folder also when the remote's base path is wrong, and calling that "no snapshots" would hide a configuration error. So after `StorageNotFound` on the game folder the engine runs `stat(RelPath.root)`: an existing root means "no snapshots", a missing root means `basePathMissing`. This costs one request, only in the not-found case. On a storage folder remote a missing root already gives `StorageAccessLost` (FA design 6), so the check finds an existing root there.

### 3.9 Decision D9: 3 `list` calls at once inside a snapshot, one snapshot at a time

A save folder can have many subfolders, and each needs one `PROPFIND` round trip. With 100 subfolders and 50 ms per request, a strict one-by-one walk takes 5 s per snapshot; 3 at a time takes under 2 s. `WebDavStorage` allows 4 connections per host (WD design 5.1), so 3 leaves one free. Walking snapshots one at a time keeps the order newest first (the default selection gets its details first) and keeps the code to one pool of workers.

## 4. A remote from the configuration

### 4.1 `RemoteOpener` (`platform/remote_opener.dart`, `adapters/remote_services.dart`)

```dart
abstract interface class RemoteHandle {
  RemoteStorage get storage;
  /// Releases the storage's resources. Safe to call more than once.
  void close();
}

abstract interface class RemoteOpener {
  /// Sends nothing and reads no password. Throws StorageException when the
  /// saved remote cannot be used (for example an address that no longer parses).
  RemoteHandle open(Remote remote);
}
```

```dart
final class AppRemoteOpener implements RemoteOpener {
  AppRemoteOpener({required FolderAccess folders, required SecretStore secrets,
                   required OperationLog log, HttpClient Function()? clientFactory});

  @override
  RemoteHandle open(Remote remote) => switch (remote) {
    model.StorageFolderRemote r => _Handle(StorageFolderRemote(folders, FolderRef(r.folder)), () {}),
    WebDavRemote r => _webdav(createWebDavStorage(r, secrets: secrets, log: log, clientFactory: clientFactory)),
  };
}
```

The domain model and the adapter are both named `StorageFolderRemote`; `remote_services.dart` imports the model with the prefix `model`. `clientFactory` exists for the tests against the fake server and the CI servers (a test CA); `main.dart` does not pass it, and for a pinned remote `webdav-tls` ignores it anyway (WT1.3). `close()` of a WebDAV handle calls `WebDavStorage.close()`; the storage folder handle has nothing to release.

### 4.2 `resolveGame` (`engine/game_target.dart`)

```dart
final class GameTarget { final Game game; final Remote remote; final RelPath gameFolder; }
sealed class GameTargetResult  // GameTargetFound(GameTarget) | GameTargetError(SyncError)
GameTargetResult resolveGame(AppConfig config, String gameId);
```

Order: find the game (`gameMissing`), find the remote by `game.remoteId` (`remoteMissing`), compute `gameFolderName(game.label)` and reject an empty result (`invalidGameFolderName`; R3.5 prevents saving such a game, but a config edited by hand can hold one). `RelPath` rejects nothing that `gameFolderName` can produce (it yields `[a-z0-9-]+`).

## 5. Retry helper (`engine/retry.dart`)

```dart
typedef Wait = Future<void> Function(Duration);

final class RetryPolicy {
  const RetryPolicy({this.delays = const [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4)]});
  final List<Duration> delays;   // one entry per repeat; 3 repeats by default
}

Future<T> withRetry<T>(
  String operation,               // for the log, such as 'snapshots.list'
  Future<T> Function() call, {
  RetryPolicy policy = const RetryPolicy(),
  CancelToken? cancel,
  OperationLog? log,
  Wait wait = _realWait,          // Future.delayed
});
```

Loop: `cancel?.throwIfCancelled()`, run `call()`. On `StorageNetworkError` with a repeat left: log (section 10), then wait with `Future.any([wait(delay), cancel.whenCancelled])`, then `throwIfCancelled()` and repeat. On `StorageNetworkError` with no repeat left: rethrow it. Anything else: rethrow at once (SL3.2). The helper keeps the original stack trace (`Error.throwWithStackTrace`).

The doc comment states the rule of SL3.6 on non-idempotent calls.

## 6. Listing

### 6.1 Classification (`engine/game_folder.dart`)

```dart
final class GameFolderContents {
  final List<SnapshotName> snapshots;   // newest first, no duplicates
  final List<SnapshotName> partials;    // names inside `.partial-` folders, newest first
  final int ignored;                    // everything else
}
GameFolderContents classifyGameFolder(Iterable<RemoteEntry> entries);
```

For each entry: a folder whose name parses with `SnapshotName.tryParse` is a snapshot; a folder whose name parses with `PartialSnapshot.tryParse` is a partial; everything else, including files with a snapshot name, `.save-sync-test-*` folders and names that look like snapshots but are not, is ignored. Duplicates (a broken listing) are dropped through a `Set`. Sorting uses `sortNewestFirst`. The function is pure and does no I/O.

### 6.2 Results

```dart
final class SnapshotInfo { final SnapshotName name; String get folderName; }

sealed class SnapshotListResult
final class SnapshotsFound    { List<SnapshotInfo> snapshots; SnapshotInfo get defaultSelection /* snapshots.first */; int partialCount; int ignoredCount; }
final class NoSnapshots       { NoSnapshotsReason reason /* folderMissing, empty */; int partialCount; }
final class ListingFailed     { SyncError error; }
final class ListingCancelled  {}
```

### 6.3 Algorithm (`SnapshotListing.listIn`)

```
listIn(storage, gameFolder, cancel):
  try entries = withRetry('snapshots.list', () => storage.list(gameFolder, cancel))
  on StorageNotFound:
    root = withRetry('snapshots.list', () => storage.stat(RelPath.root, cancel))
    return root == null ? ListingFailed(basePathMissing) : NoSnapshots(folderMissing, 0)
  contents = classifyGameFolder(entries)
  return contents.snapshots.isEmpty ? NoSnapshots(empty, contents.partials.length)
                                    : SnapshotsFound(...)
  StorageCancelled -> ListingCancelled; other StorageException -> ListingFailed(map(e))
```

`list(config, gameId, {cancel})` is `resolveGame`, `opener.open`, `listIn`, `close` in `finally`, and the log entry of section 10. `listIn` writes no log entry, so `push` can call it inside its own operation without a second `snapshots.list` entry.

A game folder that is a file gives `StorageOtherError` from both adapters ("This is a file, not a folder." from WebDAV, the folder-access message from a storage folder) and becomes the kind `other`.

## 7. File count and total size (`engine/snapshot_details.dart`)

```dart
sealed class SnapshotDetails
final class DetailsPending   {}
final class DetailsLoaded    { int fileCount; int? totalBytes /* null when a size is unknown */; }
final class DetailsGone      {}
final class DetailsFailed    { SyncError error; }
final class DetailsNotLoaded {}

Future<SnapshotDetails> walkSnapshot(RemoteStorage storage, RelPath snapshot,
    {CancelToken cancel, int parallel = 3, int maxDepth = 64, int maxFiles = 100000, ...retry});
```

Walk: a queue of folders starting with the snapshot folder; up to `parallel` workers take a folder, `withRetry(list)` it, add files to the counters and subfolders to the queue. Depth is the number of segments below the snapshot folder; a subfolder past `maxDepth` or a file count past `maxFiles` ends the walk with `tooLarge`. Only counters are kept (SL5.8); the queue holds folders not yet listed, which is bounded by the number of folders.

Outcomes: `StorageNotFound` from any `list` of the walk gives `DetailsGone` (SL5.4); `StorageCancelled` stops the workers and gives `DetailsNotLoaded`; any other error gives `DetailsFailed(map(e))`. When one worker fails, the others finish their request in flight and take no new folder.

The details loop in `watch` walks the snapshots newest first, emits a state after each, and after a `DetailsFailed` that is not `tooLarge` marks the rest `DetailsNotLoaded` and stops (D6).

## 8. States and the stream (`SnapshotListing.watch`)

```dart
sealed class SnapshotListState
final class ListLoading    {}
final class ListReady      { List<SnapshotInfo> snapshots; SnapshotInfo defaultSelection; int partialCount; int ignoredCount;
                             Map<SnapshotName, SnapshotDetails> details; bool detailsComplete; }
final class ListEmpty      { NoSnapshotsReason reason; int partialCount; }
final class ListFailed     { SyncError error; }

Stream<SnapshotListState> watch(AppConfig config, String gameId);
```

`watch` uses a `StreamController` (single subscription). `onListen` starts the work with a fresh `CancelToken`; `onCancel` cancels the token, and the work closes the handle in `finally` (SL6.3). After a cancel nothing is added to the controller. The sequence is `ListLoading`, then `ListReady` with every detail `DetailsPending` (or `ListEmpty` or `ListFailed`, after which the stream closes), then one `ListReady` per snapshot as its details change, the last one with `detailsComplete: true`, then close.

Everything runs inside one `try`; an exception that is not a `StorageException` becomes `ListFailed(other)` before the listing, or `DetailsFailed(other)` during the details (SL6.4, SL7.4). The stream never carries an error event.

Riverpod 3 pauses the subscription of a provider whose widgets are not visible. The engine keeps working while paused and the controller buffers the states (at most the number of snapshots plus two), so a paused list is complete when it is shown again.

## 9. Errors (`engine/sync_error.dart`)

```dart
enum SyncErrorKind { network, wrongCredentials, forbidden, passwordUnavailable, trustRequired, accessLost,
                     basePathMissing, notFound, gameMissing, remoteMissing, invalidGameFolderName,
                     invalidRemote, tooLarge, other }

final class SyncError {
  final SyncErrorKind kind;
  final String message;                    // plain language, with the action
  final AccessLostReason? accessLost;      // for accessLost
  final StorageTrustRequired? trust;       // for trustRequired: certificate or http:// problem
  final String? errorType;                 // the exception's runtime type, for the log only
}
SyncError syncErrorOf(Object error);
```

| Thrown | Kind | Message |
|---|---|---|
| `StorageNetworkError` | `network` | the exception's message |
| `StorageAuthFailed`, `credentials` | `wrongCredentials` | the exception's message |
| `StorageAuthFailed`, `forbidden` | `forbidden` | the exception's message |
| `StorageAuthFailed`, `passwordUnavailable` | `passwordUnavailable` | the exception's message |
| `StorageTrustRequired` | `trustRequired` (with `trust`) | the exception's message |
| `StorageAccessLost` | `accessLost` (with the reason) | the exception's message |
| `StorageNotFound` | `notFound` | the exception's message |
| `StorageAlreadyExists`, `StorageOtherError` | `other` | the exception's message |
| an exception from `open` | `invalidRemote` | the exception's message ("The server address of this remote is not valid. Open the remote and check it.") |
| not found, root missing (D8) | `basePathMissing` | "The base path of this remote was not found. Open the remote and check the base path." |
| game ID not in the config | `gameMissing` | "This game no longer exists. Go back to the game list." |
| `remoteId` not in the config | `remoteMissing` | "The remote of this game was deleted. Edit the game and choose a remote." |
| empty game folder name | `invalidGameFolderName` | "The label of this game has no letter a-z or digit, so it has no folder on the remote. Edit the game and change its label." |
| limits of SL5.6 | `tooLarge` | "This snapshot has more than 100,000 files or 64 folder levels, which the app cannot handle." |
| anything else | `other` | "Something went wrong while reading the remote. Try again." |

`StorageCancelled` is not mapped: it becomes `ListingCancelled` or `DetailsNotLoaded`. The messages of `StorageException` are already plain language with an action and free of secrets (F design 6.2, WD10.1, WT); the engine adds none of its own text to them. A test runs every row.

## 10. Logging

| Operation | Level | When | Fields |
|---|---|---|---|
| `snapshots.list` | info | `SnapshotsFound`, `NoSnapshots` | `game` (ID), `folder` (game folder name), `remote` (`webdav` or `storageFolder`), `result` (`found`, `folderMissing`, `empty`), `snapshots`, `partials`, `ignored` |
| `snapshots.list` | error | `ListingFailed` | `game`, `folder`, `remote`, `kind`, `error` (type) |
| `snapshots.list` | info | `ListingCancelled` | `game`, `result: cancelled` |
| `snapshots.details` | info, or warning when a snapshot failed | end of the details | `game`, `loaded`, `gone`, `failed`, `notLoaded`, `cancelled` (`true`/`false`) |
| `engine.retry` | warning | before each repeat | `op` (such as `snapshots.list`), `attempt` (2 to 4), `waitMs`, `error` (type) |

The label is not logged (a user may not want it in an exported log, and the ID is enough to match entries). Folder locators and URLs are never logged (SL8.3). The WebDAV adapter keeps writing its own `webdav.request` warnings; a game with no folder yet therefore adds one `webdav.request` warning (404) per listing (open point 14.3).

A listing of a game with 5 snapshots writes 2 entries, about 400 bytes; the 1 MB log holds several thousand listings.

## 11. Wiring (`ui/providers.dart`, `main.dart`)

```dart
final Provider<RemoteOpener> remoteOpenerProvider = Provider((ref) => throw UnimplementedError('remoteOpenerProvider'));

final Provider<SnapshotListing> snapshotListingProvider = Provider((ref) =>
    SnapshotListing(opener: ref.watch(remoteOpenerProvider), log: ref.watch(operationLogProvider)));

final snapshotListProvider = StreamProvider.autoDispose.family<SnapshotListState, String>(
  (ref, gameId) async* {
    final AppConfig config = await ref.watch(appConfigProvider.future);
    yield* ref.watch(snapshotListingProvider).watch(config, gameId);
  },
  retry: (int count, Object error) => null,
);
```

A change of `appConfigProvider` (the user edits the remote) rebuilds the provider, which cancels the old listing and starts a new one. `main.dart` builds `AppRemoteOpener(folders: folders.access, secrets: secrets, log: log)` and adds the override. No screen uses the providers yet; `sync-ui` does.

## 12. Tests

### 12.1 `FaultyRemoteStorage` (`test/fakes/faulty_remote_storage.dart`)

Wraps any `RemoteStorage`. Rules match a method and a path (exact, or "under"), and give an exception for given attempts (`first n`, `always`, `on attempt k`). `hold(method, path)` returns a gate: the call waits until the test opens it, and the gate reports the `CancelToken` it received, so a test can check that a cancel reached the call. `calls` records each call (method, path) in order; `inFlight` and `maxInFlight` count concurrent calls for D9. A `FakeRemoteOpener` returns a handle around it and counts `open` and `close`.

### 12.2 Look-alike names

A table in `game_folder_test.dart`, each row a name, its entry type and the expected class:

- snapshots: `2025-01-12_14-30-05_handheld`, `2025-01-12_14-30-05_a`, a 24-character device name, `2025-01-12_14-30-05_-`;
- partials: `.partial-2025-01-15_08-00-00_laptop`;
- ignored: the same snapshot name as a file; `.partial-.partial-2025-…`; `.partial-garbage`; `2025-02-30_10-00-00_laptop` (30 February); `2025-13-01_…`; hour 24; second 60; `0000-01-01_…`; `2025-1-12_…`; `2025-01-12_14-30-05_Laptop` (upper case); `2025-01-12_14-30-05_laptop ` (trailing space); `2025-01-12_14-30-05_laptop.zip`; `2025-01-12 14-30-05_laptop`; `2025-01-12_14:30:05_laptop`; a 25-character device name; full-width digits; `.save-sync-test-0a1b2c`; `snapshots`; an empty-looking name `_`.

The same names (except the ones a file system or server refuses, such as `:` on some servers) build the game folder of the integration tests.

### 12.3 Test list

- `retry_test.dart`: success first time (1 call, no log); network error then success (2 calls, one `engine.retry` entry with `attempt: 2`, `waitMs: 1000`); 4 network errors (4 calls, waits 1 s, 2 s, 4 s from the fake `Wait`, the last error rethrown with its stack trace); each non-network `StorageException` and a `StateError` (1 call); cancel during the second wait (ends at once, no third call); cancel before the first call (no call).
- `game_target_test.dart`: every result of 4.2.
- `game_folder_test.dart`: the table of 12.2, duplicates, sort with equal timestamps from two devices, newest first.
- `snapshot_listing_test.dart`: `SnapshotsFound` with counts and default; `NoSnapshots(empty)` with only partials and look-alikes; `NoSnapshots(folderMissing)`; `basePathMissing`; a game folder that is a file; each error of section 9 through `FaultyRemoteStorage`; `invalidRemote` from an opener that throws; a network error twice then success; cancel during `list` (`ListingCancelled`, handle closed); the target folder is never touched (the listing gets no `FolderAccess`, and the fake remote's `calls` hold only `list` and `stat`); `watch` state order; a `StateError` inside the walk gives a `failed` detail and no error event; log entries of section 10.
- `snapshot_details_test.dart`: counts and totals over nested folders; empty snapshot (0 files, 0 bytes); empty subfolders not counted; a file with unknown size gives `totalBytes == null`; a snapshot deleted before and during its walk (`gone`, next one loads); a failure stops the rest (`notLoaded`, no more calls); `tooLarge` by depth and by count, next one loads; at most 3 calls in flight; newest first order of the walks; cancel during the walk (no call after the one in flight).
- `many_files_test.dart`: 5 snapshots of 2,000 files each, in 20 folders of 100, with sizes `i % 1000`; checks every count and total, and that `list` was called once per folder.
- `remote_opener_test.dart`: a storage folder model gives a working storage on a temporary folder; a WebDAV model gives a storage that talks to the fake server; `open` sends no request and does not read the password (the fake secret store counts reads); an invalid saved address throws `StorageOtherError`; `close` twice is safe.
- `snapshot_listing_folder_test.dart`: the look-alike game folder and the 10,000-file tree on a temporary folder through `LocalFolderAccess` and `AppRemoteOpener`; a missing game folder; a missing remote folder (`accessLost`).
- `snapshot_listing_webdav_test.dart`: the same against `FakeWebDavServer`; a 401 (`wrongCredentials`); a missing base path (`basePathMissing`); an untrusted certificate (`trustRequired` with the certificate); the leak check of SL8.3 over every log entry and every `SyncError.message`.
- `snapshot_listing_server_test.dart`: section 13.
- `snapshot_list_provider_test.dart`: a `ProviderContainer` with a fake opener whose `list` is held; listen, then close the subscription; the gate reports a cancelled token and the handle is closed. A second test: a config change starts a new listing.

## 13. Real servers

`snapshot_listing_server_test.dart` uses `TestServer` from `webdav-compat` and is skipped without `WEBDAV_TEST_URL`. It makes a fresh folder, uses it as the base path of a `WebDavRemote`, and opens it through `AppRemoteOpener` with the test `clientFactory`. Groups:

1. Look-alikes: a game folder with 3 snapshots, 1 partial with a file in it, and the names of 12.2 that every CI server accepts; the result and counts. On nginx the partial is not listed (`hidesDotNames`), so the expected `partialCount` comes from `ServerProfile.listedName`.
2. Missing game folder and missing base path.
3. 10,000 files: the tree of `many_files_test.dart`, uploaded with 4 uploads at once (about 10,000 `PUT`s), then listed with details. The test prints the upload time and the details time. Timeout 20 minutes.
4. Wrong password, last (WC2.5).

CI: the `webdav-compat` job adds the file to its test step. Each entry must stay under its 30-minute limit (WC8.4). If the Nextcloud entry goes over, its 10,000-file group runs with 2,000 files instead, and section 15 records why, as `webdav-compat` did for large files (WC D9).

## 14. Open points and risks

1. **Retry count.** R10.3 ("retry up to 3 times") and the spec prompt ("3 attempts") differ. D3 follows R10.3: 4 attempts. If the prompt is what was meant, `RetryPolicy` changes to two delays and no other code changes.
2. **Worst case time.** A server that accepts connections and never answers takes 4 × 60 s (the WebDAV header limit) plus 7 s before the listing fails. Unreachable servers fail in seconds (`SocketException`). The user can leave the list, which cancels at once. Shorter limits for listings would need a change in `webdav-remote`; not done here.
3. **Log noise.** A game with no folder on a WebDAV remote adds a `webdav.request` 404 warning per listing (section 10). The adapter does not know that the 404 was expected. Accepted.
4. **No cache.** Each opening of the list walks every snapshot again. On slow WebDAV with many snapshots this repeats work; a cache keyed by snapshot name is safe (a snapshot never changes once renamed from `.partial-`) and can be added in `sync-ui` if the measured time asks for it.
5. **Unknown sizes.** Every CI server reports file sizes in listings (WC design 13). A server that does not would show no total size; the file count still works.
6. **Partial snapshots on nginx** are invisible, so `partialCount` is 0 there. nginx is already "not usable" in the compatibility table (WC3.14).
7. **Riverpod pause** (section 8): checked in the provider test only through the API; the screen spec checks it on a real widget tree.

## 15. Results of the build

Authoring sandbox: Flutter 3.50.4, Dart 3.14.4, `rclone` 1.68.2. Docker is not available there, so Apache, nginx and Nextcloud ran on CI only. `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and the whole `flutter test` (1,717 passed, 59 skipped, the skips being the root-user and real-server tests) are clean.

Times of the 10,000-file group (5 snapshots of 2,000 files in 20 folders; 4 uploads at once; CI runner, run `53031312482`):

| Server | Upload | List and details |
|---|---|---|
| rclone | 26 s (18 s in the sandbox) | under 1 s |
| Apache | 25 s | under 1 s |
| nginx | 19 s (33 s on the first run) | under 1 s |
| Nextcloud, 2,000 files (fallback) | 372 s | 3 s |

Nextcloud: the first CI run with 10,000 files hit the 20-minute limit of the test without finishing the upload. Its rate is about 5 files per second, so 10,000 files would need about 31 minutes. The fallback of section 13 applies: `ci.yml` sets `SNAPSHOT_LISTING_FILES` to 400 (5 x 400 = 2,000 files) for Nextcloud, and 2,000 for the others. The listing and details code was not the slow part: the 3 s for 2,000 files shows that the walk is fast, and the check of every count and total passes. The 10,000-file listing itself is covered on `FakeRemoteStorage`, a temporary folder, rclone, Apache and nginx.

Findings:

- The retry count stays at 4 attempts (open point 1).
- The details loop emits one state per walked snapshot. When a walk fails, the failed snapshot and the `notLoaded` rest arrive together in the last state, which has `detailsComplete: true`.
- A name that appears twice in a listing counts once and is not counted as ignored.
- `FaultyRemoteStorage` makes a held call end with `StorageCancelled` when its token is cancelled; the provider test relies on it.
- The test helper `TestServer` now has `remote()`, `opener()` and `clientFactory`, so server tests open remotes through `AppRemoteOpener` as the app does.
- Review follow-ups (CodeRabbit): a cancel that arrives while a call returns, or while the final log entry is written, now gives `ListingCancelled` (SL6.6); the check is in `listIn` and `_listAndLog`, not in `withRetry`, because a later `push` must not lose a finished `createFolder` or `rename`. The walk of a snapshot has its own stop token, cancelled on the first stop-worthy failure, so a worker that waits to retry sends no request (SL5.5). `gone` and `tooLarge` do not stop siblings, and a real failure from a sibling takes precedence over them. Not done: cancelling the native Android `list` query (`ContentResolver.query` takes a `CancellationSignal`); it belongs to `folder-access`.
