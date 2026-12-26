# Requirements: folder-access

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed spec `project-foundation` defined the `FolderAccess` and `RemoteStorage` interfaces, `RelPath`, and the `StorageException` family in `lib/platform/`. This spec implements them for local folders on Linux and Android, adds the folder picker, the folder overlap check and the storage folder remote, and runs the storage folder part of "Test connection".

## Scope

In scope: `FolderAccess` for Linux paths and Android tree URIs, a `FolderPicker` for both, the overlap check, `StorageFolderRemote`, the storage folder part of "Test connection", the small interface additions this needs, tests, and documentation of Flatpak, AppImage and USB OTG behavior.

Out of scope: WebDAV and secrets (`webdav-remote`), push, pull, backups and retention (`sync-engine`), screens (`controller-ui`; this spec only provides the picker calls), Flatpak and AppImage build files (`packaging`; this spec states what the build must grant).

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### FA1. One interface for folder trees

**User story:** As a developer, I want one interface for reading and writing folder trees, so that game target folders and storage folder remotes use the same code on both platforms.

1.1 THE app SHALL have one `FolderAccess` implementation per platform: `LocalFolderAccess` for Linux paths and `AndroidFolderAccess` for Android tree URIs. Code outside `lib/adapters/` and `main.dart` SHALL use only the `FolderAccess` and `FolderPicker` interfaces.
1.2 THE `FolderAccess` interface SHALL gain a `list` method (direct children of one folder) and a `compare` method (overlap check, FA8). THE `ByteSink` interface SHALL gain a `flush` method (FA6). `StorageAccessLost` SHALL gain an optional `reason` (FA7). A new `FolderPicker` interface (FA11) and a shared `testRemoteStorage` function (FA10) SHALL be added to `lib/platform/`. There are no other changes to the interfaces from `project-foundation`. The fakes in `test/fakes/` SHALL be updated to match. (Traces to: 3.10)
1.3 THE same `FolderAccess` contract test suite SHALL run against `FakeFolderAccess` and `LocalFolderAccess`, and against `AndroidFolderAccess` in the instrumented tests. (Traces to: 10.1)
1.4 THE platform to use SHALL be chosen once at start-up in `main.dart` and given to the app through Riverpod providers (`folderAccessProvider`, `folderPickerProvider`), which tests override.

### FA2. Linux folders

**User story:** As a Linux user, I want to choose a folder or type its path, so that I can use any folder I can reach.

2.1 THE Linux `FolderRef.locator` SHALL be an absolute, normalized path with no trailing separator. (Traces to: 2.4)
2.2 THE Linux picker SHALL open the system folder chooser and return the chosen path, or null when the user cancels. (Traces to: 2.4)
2.3 THE Linux picker SHALL accept a typed path. It SHALL expand `~` and a leading `~/`, resolve a relative path against the home folder, normalize the path, and check that it is a readable folder. WHEN the check fails, it SHALL throw `StorageNotFound` (nothing there) or `StorageAccessLost` (not readable) with a message that says what to do. (Traces to: 2.4)
2.4 THE walk SHALL NOT follow symbolic links to folders. A symbolic link to a folder SHALL NOT appear in a walk or a list, and `delete` of one SHALL remove only the link. A symbolic link to a file SHALL appear as a file and SHALL be read through. (Decision D4.)
2.5 WHEN a file name cannot be represented as a `RelPath` segment (for example it contains `\`), THE walk SHALL fail with a `StorageOtherError` that names the folder it is in, and SHALL NOT skip the file silently.

### FA3. Linux sandboxes and keeping access

**User story:** As a Flatpak or AppImage user, I want folder access to keep working after a restart, so that I do not pick the same folder every time.

3.1 WHEN the app runs in a Flatpak sandbox, THE picker SHALL use the folder chooser through the desktop portal, so that the app needs no static file system permission. The locator stored for a chosen folder SHALL be the document portal path (`/run/user/<uid>/doc/<id>/<name>`) that the portal returns. (Traces to: 2.4, 9.4)
3.2 THE design SHALL explain how access is kept across restarts for a Flatpak build (document portal), for an AppImage or plain binary (ordinary file system permissions), and what the user sees when access is gone.
3.3 THE app SHALL NOT need `--filesystem=host`, `--filesystem=home` or other broad permissions. WHEN the user types a path that the sandbox cannot see, THE app SHALL report it as not accessible and tell the user to use the chooser.
3.4 THE overlap check SHALL resolve document portal paths to the host path before comparing (FA8).

### FA4. Android folders

**User story:** As an Android user, I want to pick a folder with the system picker and keep access to it, including a folder on a USB drive.

4.1 THE Android `FolderRef.locator` SHALL be a tree URI (`content://<authority>/tree/<tree document ID>`) returned by the system folder picker (`ACTION_OPEN_DOCUMENT_TREE`). (Traces to: 2.4, 3.6)
4.2 WHEN the user picks a folder, THE picker SHALL take a persistable read and write permission for it and SHALL check that the permission is in the list of persisted permissions before it returns the folder. IF it is not, THE picker SHALL throw `StorageAccessLost`. (Traces to: 2.4, 3.6)
4.3 THE permission SHALL survive app restarts and device reboots without further user action. (Traces to: 2.4, 3.6)
4.4 THE app SHALL work with folders on USB drives connected over OTG. WHEN the drive is unplugged, THE operations SHALL fail with `StorageAccessLost` (reason `unavailable`), and SHALL work again without picking the folder again once the drive is plugged back in. (Traces to: 2.4, 3.7)
4.5 THE Android build SHALL NOT request `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE`, `WRITE_EXTERNAL_STORAGE` or any other storage permission. A test SHALL fail when the merged manifest contains one. (Traces to: 9.4)
4.6 THE picker SHALL provide a `release` method that drops the persisted permission for a folder. Android limits an app to 128 persisted permissions (512 from Android 11), so the UI must call it when a folder is no longer used by any game or remote.
4.7 THE Android implementation SHALL be a platform channel written in Kotlin in this repository, not a third-party plugin (decision D2).

### FA5. Operations

**User story:** As the sync engine, I want the same operations on every folder, so that I do not write platform code.

5.1 `walk` SHALL yield every file and folder below the root recursively, as `FolderEntry` with a relative path and, for files, the size in bytes. A folder SHALL be yielded before its contents. The root itself SHALL NOT be yielded. Order is otherwise not defined.
5.2 `list` SHALL return the direct children of one folder. It SHALL throw `StorageNotFound` when the folder does not exist and `StorageOtherError` when the path is a file.
5.3 `openRead` SHALL return a stream of chunks. Errors SHALL arrive through the stream. `StorageNotFound` for a missing file, `StorageOtherError` for a folder.
5.4 `openWrite` SHALL create or replace a file. WHEN `overwrite` is false and the file exists, it SHALL throw `StorageAlreadyExists`; the check and the creation SHALL be one step where the platform allows it. WHEN the parent folder is missing, it SHALL throw `StorageNotFound`. After `close` completes, the data SHALL have been handed to the storage device (Linux: `fsync`).
5.5 `createFolder` SHALL create one folder, `StorageNotFound` when the parent is missing and `StorageAlreadyExists` when the path exists, as a file or as a folder.
5.6 `rename` SHALL never overwrite: `StorageAlreadyExists` when the destination exists, `StorageNotFound` when the source or the destination's parent is missing. It SHALL be atomic for a folder on Linux. On Android it SHALL support renaming in place and moving a file or folder to another parent with the same name. Moving and renaming in one call on Android SHALL throw `StorageOtherError`. This is enough for the `.partial-` step (R4.3), which renames in place. (Traces to: 4.3)
5.7 `delete` SHALL delete a file, a symbolic link, or a folder with everything in it. It SHALL throw `StorageNotFound` when the path is missing and `StorageOtherError` for the root itself.
5.8 `stat` SHALL return null for a missing path and the entry otherwise.
5.9 `freeSpace` SHALL return the free bytes on the volume of the root where the platform reports it, and null otherwise (Linux: `df`; Android: the volume's `availableBytes` from the documents provider, which the external storage provider does not give to an app with only a tree grant, so the answer there is usually null). It SHALL NOT guess, and a refused query SHALL NOT count as lost access. The sync engine treats null as "unknown" (R6.4). (Traces to: 6.4)
5.10 `walk` and `list` SHALL stop with `StorageCancelled` when a `CancelToken` is cancelled.
5.11 Every operation SHALL validate its `RelPath` through the type, so that a path cannot leave the root (`..`, separators). The root `FolderRef` SHALL be validated as in 2.1 and 4.1; a malformed locator SHALL throw `StorageOtherError`. (Traces to: 9.5)

### FA6. Streaming

**User story:** As a user with a 4 GB save file, I want the app to copy it without running out of memory.

6.1 NO operation SHALL read a whole file into memory. Reads SHALL deliver chunks of at most 1 MiB. Writes SHALL write each chunk as it arrives. (Traces to: 10.1)
6.2 THE `ByteSink.flush` method SHALL complete when everything added so far has been written to the platform. Callers that stream large files SHALL await `flush` after each chunk, so that memory stays bounded when the destination is slower than the source. A helper `pipeToSink` SHALL do this and SHALL be used by `StorageFolderRemote.upload`. (Traces to: 10.1)
6.3 Sizes and offsets SHALL be Dart `int` (64-bit). A test SHALL read a file larger than 4 GiB. (Traces to: 10.1)
6.4 THE Android channel SHALL move file data in chunks that the Dart side requests one at a time, so that a fast reader cannot fill memory. (Traces to: 10.1)
6.5 THE app SHALL handle a tree of 10,000 files. On Android, resolving a path SHALL NOT list the whole parent folder for every file on providers where that can be avoided (design 5.4). (Traces to: 10.2)

### FA7. Lost access

**User story:** As a user, I want the app to ask me to pick a folder again when it can no longer reach it, instead of showing a confusing error.

7.1 WHEN the app cannot reach the root folder of a `FolderRef`, THE operation SHALL throw `StorageAccessLost`, not `StorageNotFound` or `StorageOtherError`. This covers: permission revoked or never granted, folder deleted or moved, drive unplugged or unmounted, and a Flatpak document that no longer exists. (Traces to: 3.7)
7.2 `StorageAccessLost` SHALL carry a `reason`: `permission` (the grant is gone; the user must pick the folder again) or `unavailable` (the folder or drive is missing; plugging the drive in again may be enough) or `unknown`. The message SHALL say which action to take. (Traces to: 3.7, 10.4)
7.3 WHEN an operation on a path inside a reachable root fails with "not found", it SHALL throw `StorageNotFound`. THE implementation SHALL tell the two cases apart by checking the root when an error is ambiguous.
7.4 `stat(root, RelPath.root)` SHALL be the access check. It returns the root entry, or throws `StorageAccessLost`. No separate verify method exists.
7.5 THE error messages SHALL NOT contain absolute paths, tree URIs or document IDs. They MAY contain the relative path. (Traces to: 9.3)

### FA8. Folder overlap check

**User story:** As a user, I want the app to refuse a game whose target folder and storage folder overlap, because a pull would then delete the snapshots or a push would copy a folder into itself.

8.1 `FolderAccess.compare(a, b)` SHALL return a `FolderRelation`: `disjoint`, `same`, `aInsideB`, `bInsideA`, or `unknown`. THE helper `overlaps` SHALL be true for every value except `disjoint`, so that `unknown` counts as overlapping. (Traces to: 3.10, 3.11)
8.2 `compare` SHALL NOT read or change the contents of either folder. It MAY read file system metadata and ask the desktop portal.
8.3 FOR Linux paths, `compare` SHALL (a) turn a document portal path into the host path the portal reports for its document, (b) resolve symbolic links of the folder, or of its longest existing parent when the folder does not exist, and (c) compare path segments, never string prefixes (`/a/saves` is not inside `/a/save`). (Traces to: 3.10)
8.4 WHEN two Linux paths differ only in letter case, THE result SHALL be `unknown`, because FAT, exFAT and NTFS volumes ignore case. WHEN a document portal path cannot be resolved, or neither path can be resolved at all, THE result SHALL be `unknown`. (Traces to: 3.11)
8.5 FOR Android tree URIs on `com.android.externalstorage.documents`, `compare` SHALL compare the volume and the path in the tree document ID (`<volume>:<path>`). The `home` volume SHALL be treated as `primary:Documents`. Two folders on different volumes SHALL be `disjoint`. (Traces to: 3.10)
8.6 FOR any other pair of Android tree URIs, `compare` SHALL return `same` when the URIs name the same authority and the same tree document ID, and `unknown` otherwise. (Traces to: 3.11)
8.7 THE comparison logic SHALL be pure functions in `lib/domain/rules/folder_overlap.dart` with table tests. The Linux adapter only does the I/O (portal, symlinks) and calls them.

### FA9. Storage folder remote

**User story:** As the sync engine, I want a storage folder to behave like any other remote, so that push and pull code does not care what the remote is.

9.1 `StorageFolderRemote(FolderAccess, FolderRef)` SHALL implement `RemoteStorage` on top of `FolderAccess`. All paths are relative to the folder. (Traces to: 2.2, 2.4)
9.2 `list` SHALL return `RemoteEntry` values with name, type and, for files, size. `modified` MAY be null. `createFolder`, `rename`, `delete` and `stat` SHALL map directly to `FolderAccess`, with the same errors.
9.3 `upload` SHALL write exactly `length` bytes with `pipeToSink`, replacing an existing file. WHEN the stream delivers fewer or more bytes than `length`, THE method SHALL throw `StorageOtherError` and SHALL try to delete the incomplete file. WHEN the stream fails or the token is cancelled, it SHALL try to delete the incomplete file and rethrow the error or throw `StorageCancelled`. It SHALL report progress as the total bytes written so far. (Traces to: 4.4, 4.8, 4.9)
9.4 `download` SHALL stream the file, report progress and stop with `StorageCancelled` on cancel.
9.5 `rename` SHALL be usable for the `.partial-<snapshot name>` to `<snapshot name>` step (R4.3) in the same parent. WHEN the storage cannot rename a folder, THE error SHALL say so, and the connection test (FA10) SHALL catch it before the first push. (Traces to: 4.3)
9.6 THE storage folder remote SHALL pass the shared `RemoteStorage` contract test (`test/fakes/remote_storage_contract.dart`).

### FA10. Test connection (storage folder part)

**User story:** As a user, I want "Test connection" to tell me whether a storage folder works before my first push.

10.1 `testRemoteStorage(RemoteStorage)` SHALL run these steps in order inside the base path and return one result per step: list the base path, create a folder, write a file of known size, check its size with `stat`, rename the file, rename the folder, delete the file, delete the folder. It lives in `lib/platform/` because `webdav-remote` reuses it. (Traces to: 2.5)
10.2 THE test names SHALL begin with `.save-sync-test-` followed by 8 random lowercase hex characters, so they never match a snapshot name (R5.3) and never collide with a user's file.
10.3 THE test SHALL clean up. WHEN a step fails, it SHALL try to delete what it created and report any leftover by name. It SHALL NOT touch any other entry. (Traces to: 2.5)
10.4 WHEN the first step throws `StorageAccessLost`, THE result SHALL carry that error as its own kind, so the UI can offer to pick the folder again. Each failed step SHALL carry the `StorageException` it threw, with its plain-language message. (Traces to: 3.7, 10.4)
10.5 THE test SHALL write no more than 16 bytes of content.

### FA11. Picker interface

**User story:** As the UI developer, I want one call to pick a folder on either platform.

11.1 `FolderPicker.pickFolder` SHALL return a `FolderRef`, or null when the user cancels. WHEN the system picker fails or the user picks a folder the app cannot keep access to, it SHALL throw a `StorageException`. (Traces to: 2.4, 3.6)
11.2 `FolderPicker.supportsTypedPath` SHALL be true on Linux and false on Android. `FolderPicker.fromTypedPath` SHALL throw `UnsupportedError` on Android.
11.3 `FolderPicker.release(ref)` SHALL drop the persisted grant on Android and do nothing on Linux. It SHALL do nothing when the grant is not held.
11.4 THE picker SHALL NOT delete or write anything in the picked folder.

### FA12. Security and privacy

12.1 THE implementation SHALL send no data over the network. The only external call is the desktop portal on D-Bus on Linux. (Traces to: 9.5)
12.2 THE implementation SHALL write nothing outside the given root, except the system temporary use of `df` (read only). A test SHALL check that a hostile relative path (`..` segments) cannot be created. (Traces to: 9.4)
12.3 THE Android manifest SHALL declare no permission for file access (FA4.5) and the instrumented test provider SHALL exist in debug builds only.
12.4 NO error message, log field or exception text SHALL contain a tree URI or an absolute path (FA7.5).

### FA13. Tests and documentation

13.1 UNIT tests SHALL run on Linux against a temporary directory: the contract suite, symbolic links, streaming (including a sparse file larger than 4 GiB), error mapping (permission, missing root), `df` parsing, portal path parsing, overlap tables, `StorageFolderRemote` with the remote contract, and `testRemoteStorage`. (Traces to: 10.1)
13.2 ANDROID tests SHALL have three layers. JVM tests (Robolectric) SHALL run the Kotlin operations against a debug-only test `DocumentsProvider` in CI. Instrumented tests SHALL run on an Android emulator in CI: the Dart contract suite through the real channel against the test provider, and a real system-picker flow on emulated external storage that checks the persisted grant, streaming of a large file, rename, delete, lost access, and that the real tree URI has the form the Dart overlap rules parse. (Traces to: 2.4, 3.6)
13.3 A manual test guide SHALL describe how to test with a real USB OTG drive and, for Linux, in a Flatpak sandbox, from an AppImage and on a Steam Deck. It SHALL be `docs/manual-tests/folder-access.md`.
13.4 THE README SHALL list the new layer folder and the new dependencies. THE layer test SHALL allow the new `adapters` layer and SHALL still fail on a violation.
