# Requirements: snapshot-listing

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed specs come first: `project-foundation` ("F<n>.<m>": models, `SnapshotName`, `OperationLog`, `RemoteStorage`, the `StorageException` family, the layer rule), `folder-access` ("FA<n>.<m>": `FolderAccess`, the storage folder remote, `FakeRemoteStorage`), `secret-store` ("SS<n>.<m>"), `webdav-remote` ("WD<n>.<m>": `createWebDavStorage`, the list of transient errors, which operations are safe to repeat), `webdav-tls` ("WT<n>.<m>": `StorageTrustRequired`) and `webdav-compat` ("WC<n>.<m>": the server matrix, server profiles).

## Scope

In scope: the first part of the sync engine. A new `engine` layer; building a `RemoteStorage` from a saved `Remote`; the retry helper of R10.3 that the later engine specs reuse; listing a game's snapshots (R5.1 to R5.5); file count and total size per snapshot, loaded after the list, with cancel; typed errors the UI can show (R10.4); operation log entries (R10.5); the providers the UI will read.

Out of scope: push, pull, local backups, retention and deleting snapshots (specs `push`, `remote-retention`, `pull`, `backup-restore`); the operation model with one operation at a time per game, progress and startup recovery (`push`); the folder overlap check (R3.10 asks for it before push, pull and restore, not before a listing); any screen, and showing local times (R8.7, `sync-ui`); new persisted fields.

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### SL1. The engine layer

**User story:** As a developer, I want the sync engine in a layer of its own that works the same for both remote types, so that push and pull code never depends on WebDAV or on a platform.

1.1 THE engine code SHALL live in `lib/engine/`. IT SHALL import only `domain`, `platform` and `engine`, and SHALL NOT import `dart:io`, `dart:ui` or Flutter. THE layer test SHALL enforce this, SHALL allow `ui` to import `engine`, and SHALL forbid `domain`, `platform`, `data` and `adapters` from importing it.
1.2 THE engine SHALL reach remotes only through `RemoteStorage` and the opener of SL2. IT SHALL NOT know the remote type except to name it in a log entry.
1.3 THIS spec SHALL NOT add persisted fields. `schemaVersion` SHALL stay 2.

### SL2. A remote from the configuration

**User story:** As the sync engine, I want one call that turns a saved remote into a `RemoteStorage`, so that every engine operation starts the same way. (`folder-access` and `webdav-remote` left this to this spec.)

2.1 `platform` SHALL define `RemoteOpener` with one method, `open(Remote)`, that returns a `RemoteHandle`: the `RemoteStorage` and a `close()` that releases what the storage holds (the WebDAV connection pool). `close()` SHALL be safe to call more than once.
2.2 `adapters` SHALL implement it. A `StorageFolderRemote` model SHALL give the storage folder adapter on `FolderRef(folder)` with the app's `FolderAccess`. A `WebDavRemote` SHALL give `createWebDavStorage` with the app's `SecretStore` and `OperationLog`, so the trust rule of `webdav-tls` applies. THE choice SHALL be an exhaustive `switch` over the sealed `Remote`, so a new remote type fails to compile until it is handled.
2.3 `open` SHALL send no request and SHALL NOT read the password. THE password SHALL be read through `SecretStore` when the first request needs it, as `WebDavStorage` does today. (Traces to: 9.1)
2.4 WHEN `open` throws a `StorageException` (for example a saved WebDAV address that no longer parses), THE engine SHALL report it as the typed error of SL7 with the kind `invalidRemote`, and SHALL NOT crash.
2.5 A pure function SHALL find a game, its remote and its game folder path in an `AppConfig` by game ID. IT SHALL return a typed error when the game is missing (`gameMissing`), when no remote has the game's `remoteId` (`remoteMissing`), or when the label gives an empty game folder name (`invalidGameFolderName`). THE game folder path SHALL be `RelPath([gameFolderName(label)])`. (Traces to: 3.3)
2.6 `main.dart` SHALL build the opener and override its provider. NO other file in `lib/` except `main.dart` SHALL import the opener's implementation.

### SL3. Retry helper

**User story:** As a user on bad Wi-Fi, I want a request that fails because of the network to be tried again before the app gives up.

3.1 `withRetry` SHALL run a call and, WHEN it throws `StorageNetworkError`, SHALL wait and run it again, up to 3 times after the first attempt (4 attempts in all), waiting 1 s, 2 s and 4 s before the repeats (design D3). AFTER the last attempt it SHALL rethrow the last `StorageNetworkError` unchanged. (Traces to: 10.3)
3.2 IT SHALL retry `StorageNetworkError` only. EVERY other error, including `StorageTrustRequired`, `StorageAuthFailed`, `StorageCancelled` and errors that are not a `StorageException`, SHALL be rethrown at once without a repeat.
3.3 WHEN the caller's `CancelToken` is cancelled during a wait, THE helper SHALL end at once with `StorageCancelled`. IT SHALL NOT start an attempt after a cancel.
3.4 EACH repeat SHALL write one `warning` entry to the operation log with the operation name, the attempt number, the wait and the error type. IT SHALL NOT log the error message, a URL or a path.
3.5 THE delays and the wait function SHALL be parameters, so tests run without real time.
3.6 THE helper SHALL wrap one call of `RemoteStorage` (one request in the words of R10.3), not a whole engine operation. A caller that wraps `upload` SHALL build a fresh stream inside the call. THE helper's documentation SHALL repeat WD design 7.2: a repeated `createFolder`, `rename` or `delete` can report "exists" or "not found" because the first attempt worked, and the caller must check with `stat`. THE helper SHALL NOT guess.

### SL4. Listing snapshots

**User story:** As a user, I want to see the snapshots of a game, newest first, so that I can pick one to pull.

4.1 THE engine SHALL list the game folder on the remote with one `list` call wrapped in `withRetry`. (Traces to: 5.1)
4.2 IT SHALL keep only entries that are folders and whose name `SnapshotName.tryParse` accepts. IT SHALL ignore folders whose names start with `.partial-`, folders and files whose names do not match the format, and files whose names match it. (Traces to: 5.3)
4.3 A pure function SHALL sort the entries of a game folder into snapshots, partial snapshots (with their parsed names) and the count of ignored entries. `remote-retention` reuses it for R7.4. WHEN a listing holds the same snapshot name twice, IT SHALL keep one.
4.4 THE snapshots SHALL be sorted newest first by the rule of R5.4 (`sortNewestFirst`), and the result SHALL name the newest as the default selection. (Traces to: 5.2, 5.4)
4.5 WHEN at least one snapshot exists, THE result SHALL be `SnapshotsFound` with the sorted snapshots, the default selection, and the counts of partial snapshots and ignored entries.
4.6 WHEN no snapshot exists, THE result SHALL be `NoSnapshots`, a result of its own and not an error, with the reason (`folderMissing` or `empty`) and the count of partial snapshots. (Traces to: 5.5)
4.7 WHEN listing the game folder throws `StorageNotFound`, THE engine SHALL check the remote's base path with `stat(RelPath.root)`. WHEN the base path exists, THE result SHALL be `NoSnapshots` with `folderMissing`. WHEN it is missing, THE result SHALL be the error `basePathMissing`, because "no snapshots" would hide a wrong base path.
4.8 A listing SHALL NOT read, write or check the target folder, and SHALL NOT write anything on the remote. (Traces to: 5.5)
4.9 `SnapshotInfo` SHALL hold the `SnapshotName` (UTC time and device name). Formatting in local time belongs to the UI (R8.7).
4.10 THE engine SHALL offer the listing in two forms: a `Future` with the result and no details (`push` uses it for the clock warning of R4.6), and the stream of SL6. A third form SHALL take an open `RemoteStorage` and a game folder path, so `push` can list on the handle it already holds.

### SL5. File count and total size

**User story:** As a user, I want to see how many files each snapshot has and how big it is, without waiting for all of it before I see the list.

5.1 AFTER the list is reported, THE engine SHALL load each snapshot's file count and total size by walking the snapshot folder with `list`, newest snapshot first. THE list SHALL always be reported before any detail, whatever the remote type (design D5). (Traces to: 5.1, assumption in section 7 of `docs/requirements.md`)
5.2 THE file count SHALL count files at every depth and SHALL NOT count folders. THE total size SHALL be the sum of the file sizes, and SHALL be null WHEN any file's size is unknown.
5.3 EACH `list` call of the walk SHALL be wrapped in `withRetry`. THE walk SHALL run at most 3 `list` calls at once and SHALL walk one snapshot at a time (design D9).
5.4 WHEN a snapshot's folder or one of its subfolders is gone during the walk (`StorageNotFound`), THAT snapshot's details SHALL be `gone` and the walk SHALL go on with the next snapshot, because another device may have deleted it.
5.5 WHEN any other error ends the walk of a snapshot, THAT snapshot's details SHALL be `failed` with the typed error, every snapshot not yet loaded SHALL be `notLoaded`, and no more requests SHALL be sent (design D6). THE list itself SHALL stay usable.
5.6 WHEN a snapshot is deeper than 64 folder levels or holds more than 100,000 files, ITS details SHALL be `failed` with the kind `tooLarge`, and the walk SHALL go on with the next snapshot. (Traces to: 10.2, which needs 10,000)
5.7 WHEN the listing is cancelled (SL6.3), THE engine SHALL send no request after the one in flight, SHALL close the remote handle, and SHALL report the snapshots not yet loaded as `notLoaded`.
5.8 THE walk SHALL keep counts only, not the entries, so memory does not grow with the number of files. (Traces to: 10.2)

### SL6. An API the UI can observe

**User story:** As the UI, I want one stream that tells me what to show on the snapshot list and stops its work when the user leaves.

6.1 `watch(config, gameId)` SHALL return a single-subscription `Stream<SnapshotListState>`. THE states SHALL be: `loading`; `listed` with the snapshots, the default selection and the details of each snapshot (`pending`, `loaded`, `gone`, `failed`, `notLoaded`); `noSnapshots`; and `failed` with the typed error. A `listed` state SHALL say whether the details are complete.
6.2 THE stream SHALL emit `loading` first, then one state for the result, then one `listed` state after each snapshot's details change. IT SHALL close after the last detail. EVERY state SHALL be immutable.
6.3 WHEN the subscriber cancels its subscription, THE engine SHALL cancel the work through a `CancelToken` and close the remote handle (SL5.7). A cancelled listing SHALL NOT be an error and SHALL NOT emit.
6.4 THE stream SHALL NOT emit an error event. EVERY failure, including an unexpected exception, SHALL arrive as a `failed` state or a `failed` detail (SL7.4).
6.5 `ui/providers.dart` SHALL declare `remoteOpenerProvider` (overridden in `main.dart` and tests), `snapshotListingProvider` (the engine object), and `snapshotListProvider`, an auto-dispose `StreamProvider` family keyed by game ID with Riverpod's automatic retry turned off. WHEN the last listener goes away (the user leaves the list), THE provider SHALL be disposed and the work cancelled. A refresh SHALL be `ref.invalidate`, which starts a new listing.
6.6 THE `Future` form of SL4.10 SHALL take an optional `CancelToken` and SHALL return `ListingCancelled` when it is cancelled.

### SL7. Typed errors

**User story:** As a user, I want a failed listing to tell me in plain words what went wrong and what to do.

7.1 THE engine SHALL report errors as `SyncError` values with a `kind`, a plain-language `message` that names the action (R10.4), and, for `trustRequired`, the `StorageTrustRequired` that carries the certificate or the `http://` problem. `push` and `pull` SHALL reuse the type. (Traces to: 10.4)
7.2 THE kinds SHALL include at least: `network`, `wrongCredentials`, `forbidden`, `passwordUnavailable`, `trustRequired`, `accessLost` (with the `AccessLostReason`, so the UI can mark the game as needing attention, R3.7), `basePathMissing`, `notFound`, `gameMissing`, `remoteMissing`, `invalidGameFolderName`, `invalidRemote`, `tooLarge` and `other`. DESIGN section 9 SHALL give the mapping from each `StorageException` and its reason.
7.3 THE message SHALL be the `StorageException`'s message where one exists, because those are already plain language (F, WD10.1), and fixed text otherwise. IT SHALL NOT hold a password, a header, a URL or a folder locator. (Traces to: 9.3)
7.4 AN exception that is not a `StorageException` SHALL become the kind `other` with a fixed message, SHALL be logged with its type only, and SHALL NOT end the stream with an error event or crash the app.

### SL8. Operation log

**User story:** As a user, I want the log to show that the app listed snapshots and what came out of it.

8.1 EACH listing SHALL write one entry, operation `snapshots.list`: `info` for `SnapshotsFound` and `NoSnapshots`, `error` for a failure. THE fields SHALL be the game ID, the remote type, the result, and the counts of snapshots, partial snapshots and ignored entries, or the error kind and the exception type. (Traces to: 10.5)
8.2 EACH details walk that ran SHALL write one entry when it ends, operation `snapshots.details`, with the counts of `loaded`, `gone`, `failed` and `notLoaded` snapshots and whether it was cancelled. IT SHALL NOT write one entry per snapshot or per folder, to keep the log under its cap. (Traces to: 10.5)
8.3 THE entries SHALL NOT hold a password, a URL, a header, a folder locator or the game label; the game ID and the game folder name are allowed. A test SHALL run a WebDAV listing with a known password and check that no log entry holds it or the `Authorization` value. (Traces to: 9.3)

### SL9. Tests

9.1 A test wrapper `FaultyRemoteStorage` SHALL inject failures into any `RemoteStorage` per method, path and attempt, SHALL be able to hold a call until the test releases it, and SHALL count calls. THE engine tests SHALL use it around `FakeRemoteStorage`.
9.2 UNIT tests SHALL cover: the retry rules of SL3 with a fake wait (each error type, the delays, cancel during a wait, the log entries); the classification of SL4.3 with a table of look-alike names (design 12.2); sorting, including equal timestamps from two devices; every result of SL4; every detail outcome of SL5; the state order of SL6.2; the error mapping of SL7; and the log entries of SL8.
9.3 A test SHALL list a remote with 10,000 files across 5 snapshots and check every count and total. IT SHALL run against `FakeRemoteStorage`, a storage folder on a temporary folder, and the CI WebDAV servers. (Traces to: 10.2)
9.4 INTEGRATION tests SHALL run the listing and the details against a storage folder remote on a temporary folder through `LocalFolderAccess` and the opener of SL2, and against the fake WebDAV server in the `check` job.
9.5 A server test SHALL run the same listing tests against every server of the `webdav-compat` matrix. WHERE a server differs (nginx leaves dot names out of listings), THE expectation SHALL come from the server profiles of WC2.3.
9.6 A provider test SHALL check that disposing `snapshotListProvider` cancels a held `list` call and closes the handle.
9.7 THE layer test, `flutter analyze --fatal-infos` and `dart format` SHALL pass.
