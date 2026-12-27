# Design: folder-access

Section numbers here are referred to by `tasks.md`. Requirement IDs (FA1 to FA13) refer to `requirements.md`.

## 1. Project layout

```
lib/
  domain/rules/folder_overlap.dart      # FolderRelation + pure comparison functions (FA8.7)
  platform/                             # pure Dart, interfaces and shared logic on interfaces
    folder_access.dart                  # + list, compare, ByteSink.flush, pipeToSink
    folder_picker.dart                  # NEW: FolderPicker
    connection_test.dart                # NEW: testRemoteStorage (shared with webdav-remote)
    storage_exception.dart              # StorageAccessLost gets `reason`
  adapters/                             # NEW layer: implementations. May use dart:io and Flutter.
    local_folder_access.dart            # Linux: dart:io
    local_errors.dart                   # errno -> StorageException
    free_space.dart                     # `df` runner and parser
    portal_paths.dart                   # Flatpak document portal path parsing + host path lookup (D-Bus)
    linux_folder_picker.dart            # file_selector_linux + typed path
    android_folder_access.dart          # MethodChannel client
    android_folder_picker.dart
    storage_folder_remote.dart          # RemoteStorage on FolderAccess
    folder_services.dart                # picks the implementation for the current OS
  ui/providers.dart                     # + folderAccessProvider, folderPickerProvider
android/app/src/main/kotlin/dev/hectorzelaya/save_sync/saf/
  SafPlugin.kt                          # FlutterPlugin + ActivityAware: channel, threading, handles
  SafOps.kt                             # all document operations; no Flutter types
  SafPicker.kt                          # picker intent, persisted grant, release
  SafErrors.kt                          # exception -> channel error code
android/app/src/debug/kotlin/.../saf/   # debug builds only
  TestDocumentsProvider.kt              # documents provider for tests
  PickerTestActivity.kt                 # hosts the system picker in emulator tests
android/app/src/debug/AndroidManifest.xml   # declares the two classes above
android/app/src/test/kotlin/.../saf/    # JVM tests (Robolectric)
  SafOpsTest.kt, RobolectricDocumentsProvider.kt
android/app/src/androidTest/            # emulator tests
  kotlin/.../saf/SafPickerTest.kt, ManifestPermissionsTest.kt, AndroidManifest.xml
integration_test/folder_access_android_test.dart            # Dart contract on the emulator
test/android_manifest_test.dart                             # permission check of the source manifests
test/ adapters/ domain/ platform/                           # unit tests
docs/manual-tests/folder-access.md
```

### 1.1 New layer `adapters` (decision D1)

`project-foundation` allows `dart:io` and Flutter plugins only in `data` (no Flutter) and `ui`, and says `platform` holds interfaces only. The Linux implementation needs `dart:io`, the Android one needs `MethodChannel` (Flutter), and both must import `platform` interfaces. `data` may import only `domain`, so neither fits there.

| Option | Result |
|---|---|
| Put implementations in `data` and let it import `platform` | Changes a rule that the layer test enforces. Mixes persistence with device I/O. Still forbids Flutter in `data`, so Android does not fit. |
| Put them in `ui` | `ui` would own file I/O. Wrong direction. |
| **New layer `adapters`: imports `domain` and `platform`, may use `dart:io` and Flutter** | One new line in the layer test. `ui` still cannot import it; only `main.dart` and tests wire it. |

`StorageFolderRemote` lives in `adapters` too. It needs no `dart:io`, but it is an implementation, and `webdav-remote` will put its client there as well. `testRemoteStorage` is logic on the `RemoteStorage` interface only, shared by two specs, so it stays in `platform`.

Layer test change: `'adapters': {'domain', 'platform', 'adapters'}`; `adapters` may import Flutter and `dart:io`; `ui` may not import `adapters`. The self-test table gets rows for these.

### 1.2 Dependencies

| Package | Why | Notes |
|---|---|---|
| `file_selector_linux` + `file_selector_platform_interface` | Linux folder chooser | Maintained by the Flutter team. GTK 3, already a build dependency. In Flatpak, GTK's native file chooser goes through the portal (section 3.2). Used through the platform interface so the Android APK does not carry the app-facing package's Android implementation. |
| `dbus` | Ask the document portal for the host path of a document (section 3.4) | Pure Dart client from Canonical. Used on Linux only. |
| `integration_test` (dev, SDK) | Run the Dart contract on the emulator | SDK package. |

No other packages. `path` is already a dependency.

## 2. Interface changes

```dart
// folder_access.dart
abstract interface class ByteSink {
  /// Copies [data]. The caller must not change [data] afterwards.
  void add(List<int> data);
  /// Completes when everything added so far has been handed to the platform.
  /// Throws the first write error.
  Future<void> flush();
  Future<void> close();
}

abstract interface class FolderAccess {
  // existing: walk, openRead, openWrite, createFolder, rename, delete, stat, freeSpace
  Future<List<FolderEntry>> list(FolderRef root, RelPath folder, {CancelToken? cancel});
  Future<FolderRelation> compare(FolderRef a, FolderRef b);
}

Future<void> pipeToSink(Stream<List<int>> data, ByteSink sink,
    {CancelToken? cancel, ProgressCallback? onProgress});
```

Why `flush` (decision D3). `ByteSink.add` returns `void`, so a fast source (a local disk or a LAN download) can queue gigabytes in memory while a slow USB drive writes. `flush` gives the caller a point to wait. `pipeToSink` awaits it after every chunk. `add` stays as it is, because adding `Future<void> add` would change every caller and the fakes for no gain.

Why `list` while `walk` exists. `RemoteStorage.list` returns the children of one folder. Calling `walk` and cutting it off would still walk the whole tree on Android. `list` is one provider query.

`compare` lives on `FolderAccess`, as `project-foundation` section 6.3 anticipated. It returns the pure `FolderRelation` from `domain`:

```dart
enum FolderRelation { disjoint, same, aInsideB, bInsideA, unknown;
  bool get overlaps => this != disjoint;   // unknown counts (R3.11)
}
```

`StorageAccessLost` gets `final AccessLostReason reason` (`permission`, `unavailable`, `unknown`; default `unknown`) as an optional named parameter. Existing call sites keep compiling.

`FolderPicker` (new, `platform/folder_picker.dart`):

```dart
abstract interface class FolderPicker {
  Future<FolderRef?> pickFolder({FolderRef? initial});   // null = cancelled
  bool get supportsTypedPath;
  Future<FolderRef> fromTypedPath(String text);           // Linux; UnsupportedError on Android
  Future<void> release(FolderRef ref);                    // Android: drop the grant. Linux: no-op
}
```

`initial` starts the chooser in that folder when the platform can (Android API 26+, GTK). It is a hint.

## 3. Linux

### 3.1 Locator and tree walking

`FolderRef.locator` = absolute normalized path (`package:path` `normalize`, no trailing `/`). `LocalFolderAccess` converts `(root, RelPath)` to a path by joining segments, which `RelPath` already makes safe. The constructor takes injectable `df` runner, portal resolver and `now`-free parameters for tests.

`walk` is an explicit loop (a queue of folders), not `Directory.list(recursive: true)`, for four reasons: a folder is guaranteed to be yielded before its contents (FA5.1); symbolic links to folders can be skipped (FA2.4); cancellation is checked per entry; and an entry that cannot be turned into a `RelPath` fails with a clear message (FA2.5). File sizes come from `FileStat`, which follows links, so a link to a file reports the target's size.

Symbolic links (decision D4). Following links to folders risks cycles and walks out of the root (a pull then deletes outside it). Skipping them silently loses data. Chosen: links to files are files; links to folders are not listed and are never followed, and `delete` of one removes the link only. This is written in the user guide for later specs. If a game keeps its saves behind a folder symlink, the user picks the real folder.

### 3.2 Choosing a folder, Flatpak and AppImage

`LinuxFolderPicker.pickFolder` calls `FileSelectorPlatform.instance.getDirectoryPath`. The plugin uses `GtkFileChooserNative`. GTK 3 uses the XDG desktop portal automatically when the process runs in Flatpak (and when `GTK_USE_PORTAL=1`), and uses its own dialog otherwise.

| Run mode | Dialog | Locator the app stores |
|---|---|---|
| Flatpak | Portal `FileChooser`, rendered by the host's portal backend | `/run/user/<uid>/doc/<doc id>/<folder name>` |
| AppImage, plain binary | GTK's own dialog (or the portal if the user sets `GTK_USE_PORTAL=1`) | the real path, for example `/run/media/deck/SD/Saves` |

`fromTypedPath` expands `~` and `~/`, resolves a relative path against `HOME`, normalizes it, and runs `stat` on it as a root: a missing path throws `StorageNotFound` ("No folder at that path."); an unreadable one throws `StorageAccessLost` with reason `permission`. Inside Flatpak a path the sandbox cannot see looks like a missing path. The picker adds the hint "Inside Flatpak, use Choose folder" to the message when it detects Flatpak (`/.flatpak-info` exists).

### 3.3 How access is kept across restarts

**Flatpak.** The portal exports the chosen folder to the document portal. The document portal keeps a record of that folder and of the app's permission on it in its permission store, outside the app's sandbox. The record stays after the app exits and after a reboot, so the locator `/run/user/<uid>/doc/<id>/<name>` keeps working with no further call. The app stores that path string in `config.json` (the `targetFolder` or `folder` field). `LocalFolderAccess` uses it like any path.

The grant is gone when: the user runs `flatpak permission-reset <app id>` or removes it in Flatseal or the system settings; the document is unexported (`flatpak document-unexport`); or the folder itself is deleted, renamed or on a drive that is not mounted. In each case the first operation finds the root unreachable and throws `StorageAccessLost` (section 6). The user picks the folder again, which creates a fresh grant.

Caveats the user can hit:
- The path under `/run/user/<uid>/doc/` is only valid in the sandbox. It must not be copied to another device (config is per device anyway).
- The document portal is a FUSE file system. `df` on it may describe the FUSE mount and not the drive. `freeSpace` returns null when the output is not usable (section 3.5) and the manual test records what the real answer is.
- Renaming a folder that the user picked, on the host, breaks the document (the portal remembers the old path). The user picks the folder again.

Requirement on `packaging`: the Flatpak needs `--talk-name=org.freedesktop.portal.Documents` only if the sandbox does not already allow it (portal bus names are open by default). No `--filesystem` finish arg is needed for chosen folders. The app's own config and temporary folders are in `~/.var/app/<id>`.

**AppImage and plain binary.** There is no sandbox. The app stores the plain path. Access lasts as long as the path stays readable and writable by the user. Normal ways to lose it: the folder is deleted or renamed; a removable drive is mounted under another path (for example `/run/media/deck/SD` becomes `/run/media/deck/SD1` when two drives have the same label); the drive is unplugged; permissions change. The first operation finds the root missing or unreadable and throws `StorageAccessLost` (reason `unavailable` or `permission`).

### 3.4 Document portal paths and the overlap check

`portal_paths.dart`:

```dart
final class PortalPath { final String documentId; final List<String> rest; }
PortalPath? parsePortalPath(String path, {required String runtimeDir});   // pure
typedef HostPathLookup = Future<String?> Function(String documentId);
HostPathLookup dbusHostPathLookup();   // org.freedesktop.portal.Documents.Info
```

A portal path is `<runtimeDir>/doc/<id>/<rest...>` where `runtimeDir` is `XDG_RUNTIME_DIR` (also `/run/flatpak/doc` is recognised). `rest[0]` is the document's own name; the rest is below it. `Info(id)` returns the host path of the document (as a null-terminated byte array) and the apps that may use it. The host folder is `hostPath` and the full host path is `hostPath` + `rest.skip(1)`. The lookup returns null on any D-Bus error, no session bus, an unknown document, or an empty answer.

`LocalFolderAccess.compare(a, b)`:

```
canon(path):
  portal = parsePortalPath(path)
  if portal != null:
      host = await lookup(portal.documentId); if host == null -> return null (unknown)
      path = join(host, rest.skip(1))
  return await resolveLongestExisting(path)     // symlinks resolved on the existing part, rest appended
relation = compareSegments(canonA, canonB)       // domain rule, case-aware (FA8.4)
if either canon is null -> FolderRelation.unknown
```

`resolveLongestExisting` calls `Directory.resolveSymbolicLinks` on the path, and while that throws not-found, on its parent, then appends the missing names. Any other error gives null (unknown).

The comparison is of path segments. `compareSegments` (domain) returns `same`, `aInsideB`, `bInsideA`, or `disjoint`; when the exact comparison says `disjoint` but a case-insensitive comparison would say anything else, it returns `unknown` (decision D5). On a case-sensitive file system, two folders that differ only by case are different folders and this rule reports them as possibly overlapping. That is a rare false alarm, and the user can rename one. The other direction would let a pull delete a snapshot store, so the rule leans safe (R3.11).

Known limits, documented for the user guide: bind mounts, hard-linked mount aliases and the same drive mounted at two places are not detected, because the app cannot learn about them without reading mount tables. A host path that the sandbox cannot see cannot have its symbolic links resolved. The portal records the real path when it exports a folder, so links in the chosen path are already gone for chosen folders. Typed paths inside the sandbox are resolved in the sandbox.

### 3.5 Free space

`freeSpace` runs `df -Pk -- <root>` with `LC_ALL=C` and no shell. It parses the second line: `Filesystem 1024-blocks Used Available Capacity Mounted on`. Available is column 4 (multiply by 1024). A file system name with spaces would shift columns, so the parser takes the numeric fields from the end of the line. Any failure (no `df`, non-zero exit, unparsable) returns null. `Process.run` has a 5 second timeout. `df` is in the freedesktop runtime used by Flatpak and on SteamOS.

### 3.6 Writes and durability

`openWrite` for `overwrite: false` creates the file with `create(exclusive: true)`, which is `O_CREAT|O_EXCL`, so the existence check and creation are one step; then it opens the file write-only. For `overwrite: true` it opens with truncation. The sink uses `RandomAccessFile.writeFrom`, chained so that writes keep their order. `flush` awaits the chain. `close` awaits the chain, then calls `RandomAccessFile.flush()` (an `fsync`) and closes. The `fsync` costs a few milliseconds per file and is wanted: a push to an exFAT USB drive followed by the user unplugging the drive should not leave half-written files that passed the size check (decision D6). When a write fails, `close` closes the file, deletes nothing (the caller decides), and throws the first error.

`rename` checks the source and the destination with `FileSystemEntity.type(followLinks: false)` and then calls `File.rename` or `Directory.rename`. Between the check and the call another process could create the destination; `rename(2)` would then overwrite a file. The window is tiny and the folder is the user's own, so it is accepted (same decision as `project-foundation` section 6.2). Renaming a folder onto an existing empty folder is caught by the same check.

Within the app, the check and the act of `rename` and `createFolder` run under a lock per root path, shared by all `LocalFolderAccess` instances, so two calls in the app cannot both pass the check (`Directory.create` succeeds when the folder already exists, so without the lock two creators would both believe they own it). The lock does not cover other processes. The same accepted window applies to three more spots, all on a folder that only the user's own programs write to: `createFolder` can succeed on a folder another process created a moment earlier; `openWrite` with `overwrite: false` creates the file with `O_EXCL` and then opens it again, because Dart cannot open with `O_EXCL`, so a replacement in between would get the sink (if that second open fails, the empty file is deleted); and a failed `StorageFolderRemote.upload` deletes by path, so it would delete another writer's replacement of the same name.

Symbolic links on the way (FA12.2). Every folder on the way to a path must be a real folder. `list` checks the folder it enters too. A link there could point outside the root, and an operation through it would read, write or delete outside, so the operation throws `StorageNotFound` (and `stat` returns null), matching D4: a link to a folder is invisible. A last part that is a link to a file is read through (D4), removed as a link by `delete`, and renamed as a link by `rename`, but `openWrite` refuses it with `StorageOtherError` rather than writing through it. The check runs before the operation (one `lstat` per part), so a link swapped in by another process in between is the same accepted window.

Failed lookups. `FileStat.stat` and `FileSystemEntity.type` say "not found" for every failed lookup, including EACCES. Wherever "not found" decides the result (`stat`, `list` entries, `delete`, `rename`), the lookup is repeated with a call that throws the real error, and only ENOENT or ENOTDIR counts as missing. `rootProblem` looks up `<root>/.` with a call that throws (`File.length`, EISDIR for a reachable folder), which needs search permission on the root and on every folder above it (`realpath` would not do: it drops `.` without entering the folder), and then opens the listing, which needs read permission. Both throw the real errno.

### 3.7 Errors

`local_errors.dart` maps `FileSystemException.osError.errorCode` (Linux errno) and the operation context:

| errno | Meaning | Mapped to |
|---|---|---|
| ENOENT (2) | missing | `StorageNotFound` for a child; if the root is also unreachable, `StorageAccessLost(unavailable)` |
| EACCES (13), EPERM (1) | no permission | root unreadable: `StorageAccessLost(permission)`; else `StorageOtherError("No permission for <rel path>.")` |
| EEXIST (17), ENOTEMPTY (39) | exists | `StorageAlreadyExists` |
| ENOTDIR (20), EISDIR (21) | wrong type | `StorageOtherError` |
| ENOSPC (28) | full | `StorageOtherError("The drive is full.")` |
| EROFS (30) | read-only | `StorageOtherError("The folder is read-only.")` |
| EIO (5), ENODEV (19), ENXIO (6), ESTALE (116) | device gone | root unreachable: `StorageAccessLost(unavailable)`; else `StorageOtherError` |
| EXDEV (18) | cross-device rename | `StorageOtherError` |
| other | | `StorageOtherError("Could not <action>.")` |

"Root unreachable" is decided by `rootProblem(root)`: it returns null when the root is a folder that can be opened for listing, and the reason otherwise (`permission` for EACCES and EPERM, `unavailable` for anything else). It runs only after an error whose errno can mean either "this item" or "the root" (the ambiguous set in the table), so a normal operation pays nothing. `stat` and `freeSpace` check the root explicitly, and so does `walk` at its start, because an empty folder and a lost folder would otherwise look alike. `stat(root, RelPath.root)` is the access check the UI and the connection test use (FA7.4).

## 4. Android: choosing the approach (decision D2)

Needs: pick a tree with a persistable grant; resolve `RelPath` to documents; list; stream read and write of files up to 4 GB; create; rename without overwrite; delete recursively; free space; distinct lost-access errors; no storage permissions.

| | Third-party: `docman` 1.2.0 | Third-party: `saf_util` 3.3.0 + `saf_stream` 4.1.0 | `file_selector_android` | **Own platform channel (Kotlin)** |
|---|---|---|---|---|
| Pick tree + persist grant | Yes | `pickDirectory`, `hasPersistedPermission`, `releasePersistedPermission` | Picks, does not persist | Yes, written for this need |
| Streaming read/write | Stream-based read; write limited to copy/save helpers | Yes (`readFileStream`, `startWriteStream` with chunks) | No | Yes, pull-based chunks with back-pressure |
| Rename without overwrite, move | Move and rename exist; overwrite behavior not documented | `rename`, `moveTo` exist; overwrite behavior not documented | No | Yes, checked explicitly |
| Free space | No | No | No | Yes (roots query) |
| Lost access vs other errors | Plugin-specific exception type | Platform exceptions with a plain code; must be classified in Dart | n/a | Classified in Kotlin by exception type and a root probe |
| Path resolution cost | Lists parent per lookup | Lists parent per lookup (`child`) | n/a | Direct document ID on the external storage provider, listing elsewhere |
| Maintenance | Last release January 2025 | Active, one maintainer | Flutter team | This repository |
| Extra code and risk | One large plugin (picker, thumbnails, share, provider) | Two plugins | Plugin only for picking | About 700 lines of Kotlin (with the picker), tested on the JVM and on an emulator |

Choice: own channel. The decisive points are: the app must tell "grant lost" from "drive unplugged" from "file missing" (FA7), which needs the exception type at the call site and a root probe; it needs free space (R6.4), which no plugin offers; and streaming with back-pressure for 4 GB files (R10.1) and exact rename semantics (R4.3, R4.7) are part of the safety story, so they should be code we can read and test. Plugin APIs would cover about half of the work and leave the other half in Dart wrappers that cannot see Android exceptions. The cost is Kotlin code that is tested by the instrumented tests (section 8). `saf_util` plus `saf_stream` is the fallback if the own code turns out to be a maintenance burden: the Dart class `AndroidFolderAccess` is the only user of the channel.

Manifest: the plugin adds no permission. R9.4 is checked by a test (section 8.3).

## 5. Android channel

### 5.1 Channel and threading

Channel `dev.hectorzelaya.save_sync/folder_access`, `StandardMethodCodec`. `SafPlugin` is registered in `MainActivity.configureFlutterEngine`. It uses a serial `BinaryMessenger.TaskQueue` (`makeBackgroundTaskQueue`) so handlers run off the main thread, in order, so the handle tables need no locks beyond `ConcurrentHashMap`. Only `pickFolder` completes later from `onActivityResult` (main thread).

Errors are `PlatformException` with these codes: `not_found`, `already_exists`, `access_lost_permission`, `access_lost_unavailable`, `cancelled`, `other`. The `message` is plain language and has no URI. `AndroidFolderAccess` maps codes to `StorageException`s.

### 5.2 Methods

All take `root` (tree URI string) and `segments` (`List<String>`) where a path is needed.

| Method | Arguments | Result |
|---|---|---|
| `pickFolder` | `initial?` | tree URI string, or null if cancelled |
| `releaseFolder` | `root` | null |
| `stat` | `root, segments` | `{dir: bool, size: int?}` or null |
| `list` | `root, segments` | list of `{name, dir, size}` |
| `openRead` | `root, segments` | handle id |
| `read` | `handle` | `Uint8List` of at most 1 MiB, or null at the end |
| `closeRead` | `handle` | null |
| `openWrite` | `root, segments, overwrite` | handle id |
| `write` | `handle, bytes` | null |
| `closeWrite` | `handle, commit` | null. `commit=true` flushes, syncs and closes. `commit=false` only closes (after an error); the caller deletes the incomplete file, as on Linux |
| `createFolder` | `root, segments` | null |
| `rename` | `root, from, to` | null |
| `delete` | `root, segments` | null |
| `freeSpace` | `root` | int or null |

`walk` is built in Dart from `list` (folder before contents; one query per folder). Its memory use is the queue of folders, not the files.

Handles are counters in a `ConcurrentHashMap`. The Dart side closes them in `finally`. The plugin closes all open handles in `onDetachedFromEngine`. A handle that Dart never closes (the Dart isolate died) lasts until the process ends; no timeout is added.

`read` is pull-based: Dart's `openRead` stream calls `read` only when the listener wants data (`async*` with `await` per chunk), so a slow consumer slows the reader. `write` is awaited by the sink chain, one chunk at a time, and `flush` awaits the chain. The channel codec copies each chunk once (the Dart `Uint8List` into a Java `byte[]`), so at any time memory holds a handful of 1 MiB chunks.

### 5.3 Picking and persisting

`SafPicker` (not the plugin) builds the intent and takes the grant, so that the emulator tests run the same code through a small test activity. `pickFolder` starts `ACTION_OPEN_DOCUMENT_TREE` with `FLAG_GRANT_READ_URI_PERMISSION | FLAG_GRANT_WRITE_URI_PERMISSION | FLAG_GRANT_PERSISTABLE_URI_PERMISSION | FLAG_GRANT_PREFIX_URI_PERMISSION`, and `EXTRA_INITIAL_URI` when `initial` is given. In `onActivityResult`:

1. If the result is not OK or has no data: return null.
2. `contentResolver.takePersistableUriPermission(uri, READ | WRITE)`. A `SecurityException` becomes `access_lost_permission`.
3. Check `contentResolver.persistedUriPermissions` has the URI with read and write. If not, release and return `access_lost_permission` ("Android did not keep access to this folder.").
4. Probe the root document (`queryDocument`). On failure, release and return the mapped error.
5. Return `uri.toString()`.

A second `pickFolder` while one is open returns `other` ("A folder chooser is already open."). The Dart side waits 10 minutes, then calls `cancelPick`, which answers the open pick with null and frees the slot; the system chooser stays on screen. Each pick launches its chooser with its own request code (`PickSlot`, a range of 256 codes from 0x7300), and a result is used only when its code is that of the open pick. A result from an abandoned chooser is therefore dropped without taking a grant, even when a newer pick is already open, instead of answering the newer pick with the old folder. If the activity is destroyed during the pick (rotation is handled by `configChanges` in the manifest; a process kill is not), the result is lost and the UI sees no answer; the Dart call has a 10 minute timeout that returns null.

Limits to show in the UI, not handled here: from Android 11 the system refuses some roots (the internal storage root, `Download`, `Android/data` and `Android/obb`; for SD cards and USB drives the root of the volume may be refused on some devices). The picker then shows its own message and the user chooses or creates a subfolder. The manual test records what the device in hand does.

`persisted limit`: 128 grants before Android 11, 512 from Android 11. `release` frees one. The same tree URI picked twice is one grant.

### 5.4 Resolving a path

`SafOps.resolve(tree, segments)` walks from the tree root document ID. For each segment it finds the child:

1. **Direct ID** (only when the authority is `com.android.externalstorage.documents`, which serves internal storage, SD cards and USB drives): the child ID is `<parentId>/<name>`, or `<parentId><name>` when the parent ID ends in `:`. It runs `queryDocument` on that ID. A result means it exists. No result means it does not: an empty cursor, a `FileNotFoundException`, or (what the real provider throws, found in the emulator run) an `IllegalArgumentException` "Failed to determine if … is child" caused by a `FileNotFoundException`. Any other error from the guess falls back to listing. This costs one query per segment, independent of the folder size.
2. **Listing** (all other providers): query the children of the parent and match `DISPLAY_NAME` exactly.

The ID format of the external storage provider is a stable, documented-by-source convention (`<volume>:<relative path>`), not an API contract. The fast path is therefore verified on every use: the cursor's `DISPLAY_NAME` must equal the segment, except that a case-insensitive match is accepted because the underlying file system ignores case. If the check fails, fall back to listing. A provider that changes its IDs costs speed, not correctness.

Why: with 10,000 files in one folder, listing the parent for each of 10,000 `openRead` calls is 10,000 × a 10,000-row query.

### 5.5 Operations on documents

- **stat, list:** columns `COLUMN_DOCUMENT_ID`, `COLUMN_DISPLAY_NAME`, `COLUMN_MIME_TYPE`, `COLUMN_SIZE`. Folder = `MIME_TYPE_DIR`. A null or negative size becomes null.
- **openRead:** `contentResolver.openInputStream(docUri)`. A `FileNotFoundException` on a document that listed fine is `not_found`.
- **openWrite:** For a new file: check that no child with the name exists (case-insensitively, through resolve), then `DocumentsContract.createDocument(parent, "application/octet-stream", name)`, then compare the returned document's display name with `name`. SAF providers may rename a conflicting name silently (`name (1)`). If the name differs, delete the created document and report `already_exists`. `application/octet-stream` stops providers from adding an extension. Then `openOutputStream(uri, "wt")`. For `overwrite: true` on an existing file: `openOutputStream(uri, "wt")` (the `t` truncates; `"w"` alone does not on some providers). `closeWrite(commit=true)` flushes and closes the stream, and `ParcelFileDescriptor`-backed providers are synced when the stream is a `FileOutputStream` (`fd.sync()`).
- **createFolder:** parent must exist; child must not exist; `createDocument(parent, MIME_TYPE_DIR, name)`; same display-name check.
- **rename (decision about moving):** destination must not exist (`already_exists`), source must exist, destination's parent must exist (`not_found`). Same parent: `DocumentsContract.renameDocument`. A null result or an `UnsupportedOperationException` becomes `other` ("This storage location cannot rename items."). Different parent, same name: `moveDocument(source, sourceParent, targetParent)` (API 24+). Different parent and different name: `other` ("not supported"), because it would take two steps with a window in which a half-moved item sits under the wrong name. The sync engine only renames in place. Moving a folder into itself is refused.
- **delete:** try `DocumentsContract.deleteDocument` on the document; for a non-empty folder some providers refuse, so on failure or when the folder still exists, delete the children depth first, then the folder. Deleting the root is `other`.
- **freeSpace:** query `DocumentsContract.buildRootsUri(authority)` with `COLUMN_ROOT_ID` and `COLUMN_AVAILABLE_BYTES` and pick the row whose root ID equals the part of the tree document ID before `:`. Where the column is missing or negative, return null. **Finding from the emulator run:** the external storage provider (internal storage, SD cards, USB drives) refuses the roots query to an app that holds only a tree grant (`SecurityException`). That is caught and gives null, never lost access. So on real devices `freeSpace` of a picked folder is usually null. R6.4 needs the free space of app-private storage (backups and downloads), which `sync-engine` reads directly, so this does not block it.

### 5.6 Errors and lost access

`SafErrors.classify(throwable, rootProbe)`:

| Exception | Meaning | Code |
|---|---|---|
| `SecurityException` | grant missing or revoked (also thrown by `queryDocument` for a tree that was released) | `access_lost_permission` |
| `FileNotFoundException`, `IllegalArgumentException` ("Failed to determine if ... is child", "Unknown URI"), `NullPointerException` from a missing provider, `DeadObjectException`, `RemoteException`, `IllegalStateException` from a closed volume | ambiguous: the child is missing, or the root is gone | probe the root: if the root cannot be queried, `access_lost_unavailable` (or `permission` when the probe throws `SecurityException`); otherwise `not_found` for read-type operations and `other` for the rest |
| `UnsupportedOperationException` | provider lacks the feature | `other` with a specific message |
| `IOException` with `ENOSPC` in the message or cause (`ErrnoException`) | full | `other("The drive is full.")` |
| other | | `other("Could not <action>.")` |

The root probe is `queryDocument` on the tree's root document. When the user unplugs a USB drive, `DocumentsContract` calls fail (the volume is no longer in the provider); the probe returns `unavailable`. When the drive is plugged in again the same call works, because the grant is recorded against the volume UUID, so no new pick is needed (FA4.4). Whether each device behaves this way is a manual test.

Messages (plain language, shown by the UI): `permission`: "Save Sync lost access to this folder. Pick the folder again." `unavailable`: "The folder or drive is not available. Connect the drive, or pick the folder again."

## 6. Lost access, both platforms

`StorageAccessLost.reason` is set by the adapters. The UI logic (later spec) is: catch `StorageAccessLost`, mark the game or remote "needs attention" (R3.7), show the message, open `pickFolder`. On `unavailable`, the UI may offer "Try again" first.

Which operations detect it: all of them. Every adapter operation catches platform errors and classifies them using the root probe (3.7, 5.6). `stat(root, RelPath.root)` is the cheap explicit check that the UI and the connection test call.

A grant can go away between the overlap check and the push. The sync engine runs the overlap check before each operation (R3.10), and each operation fails with `StorageAccessLost` on its own. Neither relies on the other.

## 7. Overlap rules (`domain/rules/folder_overlap.dart`)

```dart
enum FolderRelation { disjoint, same, aInsideB, bInsideA, unknown }

/// Segments must be already canonical (absolute, resolved). Case-aware.
FolderRelation compareSegments(List<String> a, List<String> b);

/// Tree URI strings. Pure; no Android calls.
FolderRelation compareTreeUris(String a, String b);
```

`compareSegments(a, b)`: let `n = min(len)`. Exact prefix test: if the first `n` segments are equal, then `same` when lengths are equal, `aInsideB` when `a` is longer, `bInsideA` when `b` is longer. Otherwise run the same test with segments lower-cased (`toLowerCase`, simple, no normalization); if it would give a relation, return `unknown`, else `disjoint`. The empty list is the file system root and contains everything.

`compareTreeUris(a, b)`:
1. Parse with `Uri.parse`. Require scheme `content`, path segments `['tree', <id>]` or `['tree', <id>, 'document', <doc>]` (the extra part is ignored: the tree is what the grant covers). Not parseable: `unknown`.
2. Authority = `userInfo@host` (the optional user ID in `content://10@...`). Different authorities: `unknown` (two providers may expose the same storage).
3. If the authority is `com.android.externalstorage.documents`: split the tree document ID at the first `:` into `volume` and `path`. `volume == 'home'` becomes `primary` with path `Documents/<path>`. Path segments are the non-empty parts split at `/`. Different volumes: `disjoint`. Same volume: `compareSegments(pathA, pathB)`.
4. Otherwise: identical tree document IDs: `same`; anything else: `unknown`.

Examples (all in the table test): `primary:Saves` vs `primary:Saves/Hades` = `aInsideB` swapped as appropriate; `primary:Saves` vs `primary:Savesgame` = `disjoint`; `primary:Saves` vs `1A2B-3C4D:Saves` = `disjoint`; `home:Games` vs `primary:Documents/Games` = `same`; `primary:Saves` vs `primary:saves` = `unknown`; two `com.example.provider` trees with different IDs = `unknown`.

Linux entry point: section 3.4.

Where the check is called is the sync engine's and UI's business (R3.10: on save and before each push, pull and restore). This spec supplies `compare` and the `overlaps` getter. The UI builds its sentence from the enum.

## 8. Storage folder remote and connection test

### 8.1 `StorageFolderRemote`

```dart
final class StorageFolderRemote implements RemoteStorage {
  StorageFolderRemote(this._access, this._root);
}
```

| `RemoteStorage` | Mapping |
|---|---|
| `list(path)` | `_access.list(_root, path)` mapped to `RemoteEntry(name: path.name, type, size)`. `modified` is null: the interface for folder access does not carry times, and `sync-engine` does not use them. |
| `createFolder` | `_access.createFolder` |
| `upload` | `openWrite(overwrite: true)`, `pipeToSink` with a counting wrapper, check the count equals `length`; on any failure `close` the sink, `delete` the incomplete file (errors ignored) and rethrow |
| `download` | `openRead` wrapped in a stream that checks the token and reports progress |
| `rename`, `delete`, `stat` | direct |
| cancel | checked before the call and between chunks; throws `StorageCancelled` |

The byte count check: `upload` counts bytes as they pass. Reaching `length` and receiving more is an error at once (the extra bytes are not written). Ending before `length` is an error. Both delete the partial file.

`upload` writes straight to the final name. A failure leaves nothing (best effort delete). Writing to a temporary name and renaming would double the renames on USB drives for no gain: `sync-engine` already uploads into a `.partial-` folder.

### 8.2 `testRemoteStorage` (`platform/connection_test.dart`)

```dart
enum ConnectionStep { list, createFolder, writeFile, checkSize, renameFile, renameFolder, deleteFile, deleteFolder }
final class StepResult { final ConnectionStep step; final StorageException? error; }
final class ConnectionTestResult {
  final List<StepResult> steps;        // only the steps that ran
  final List<String> leftovers;        // names that could not be cleaned up
  bool get ok; StorageException? get firstError; bool get accessLost;
}
Future<ConnectionTestResult> testRemoteStorage(RemoteStorage remote, {Random? random, CancelToken? cancel});
```

Flow: `list(root)` (a failure here is `accessLost` when the error is `StorageAccessLost`); `createFolder(.save-sync-test-<8 hex>)`; `upload(folder/probe.tmp, 16 bytes)`; `stat` size equals 16; `rename(probe.tmp → probe.renamed)`; `rename(folder → folder-renamed)`; `delete(file)`; `delete(folder)`. After the first failure the remaining steps are skipped and cleanup runs. Cleanup tries `delete` of the folder under both its names (the rename may or may not have happened) and ignores `StorageNotFound`. Any other failure goes to `leftovers`. The rename-folder step matters: it is the `.partial-` step (R4.3) and some storage (a cloud provider's documents tree) refuses it.

The name has no collision with snapshots because it starts with `.save-sync-test-` and `SnapshotName.tryParse` returns null for it (a test pins that). A crash mid-test can leave a `.save-sync-test-*` folder. The user can delete it; the app never lists it.

## 9. Wiring

`folder_services.dart`:

```dart
final class FolderServices { final FolderAccess access; final FolderPicker picker; }
FolderServices createFolderServices();   // Platform.isAndroid ? Android... : Linux...
```

`main.dart` calls it and overrides `folderAccessProvider` and `folderPickerProvider` (declared in `ui/providers.dart` with `throw UnimplementedError`, like the existing ones). `main.dart` is the only place that imports `adapters`. A `storageRemoteProvider` is not added: building a `RemoteStorage` from a `Remote` model belongs to `sync-engine`, which also needs WebDAV.

## 10. Test strategy

### 10.1 Dart unit tests (Linux, temporary directory)

| Area | Style | Notes |
|---|---|---|
| FolderAccess contract | shared suite `test/fakes/folder_access_contract.dart` | run for `FakeFolderAccess` and `LocalFolderAccess(tempDir)`: walk (nested, empty, order: folder before contents), list, stat, openRead/openWrite round trip with chunks, overwrite flag, parent missing, createFolder existing, rename (file, folder, no overwrite, missing source, missing destination parent, into itself), delete (file, tree, missing, root), cancel |
| Local only | | symbolic links (to file, to folder, loop, dangling), file name with `\`, a hostile `RelPath` cannot be built, `fsync` path runs, exclusive create under race (two openWrite calls, one wins), permission denied (chmod 000 folder; skipped when running as root), missing root and deleted root give `StorageAccessLost` with the right reason |
| Streaming | | write 64 MiB in 1 MiB chunks with `pipeToSink` and read it back with a checksum; a sparse file of 4 GiB + 1 bytes: stat reports the size, a read counts every byte and no chunk is above 1 MiB; a test that fails if `lib/adapters` contains `readAsBytes`, `readAsString`, or `readAsLines` |
| `df` | table | real output samples: normal, long name with spaces, no second line, error exit, localized header (we pass `LC_ALL=C`, but the parser must not depend on the header) |
| Portal paths | table | valid, `/run/flatpak/doc`, no id, id only, trailing slash, `..` in the middle after normalization, other `run` paths |
| Overlap | table | segment rules (FA8.3 to FA8.6) as in section 7, plus real folders on disk: same folder through a symlink, a symlink inside the other, a missing folder under an existing parent, case difference gives `unknown`, `/a/save` vs `/a/saves` |
| Linux compare with a fake portal | | `HostPathLookup` returns a path or null |
| `StorageFolderRemote` | contract | `remoteStorageContract` over `LocalFolderAccess`, plus: length mismatch (short and long) deletes the partial file, cancel mid-upload deletes it, progress totals, `rename` of a `.partial-` folder |
| `testRemoteStorage` | | all pass on a temp dir; failing rename (a wrapper that throws) shows the right step and cleans up; access lost at the first step sets `accessLost`; leftovers listed when delete fails; the name never parses as a snapshot name |
| Picker | | typed path: `~`, relative, trailing slash, missing, file not folder, unreadable; `pickFolder` with a fake `FileSelectorPlatform` |
| Layer test | | new layer rows |
| Android client (Dart) | fake channel | `AndroidFolderAccess` over a `MethodChannel` mock: error code mapping, `walk` built from `list`, stream pulls one chunk at a time and closes the handle on cancel and on error |

### 10.2 Android tests

Three layers. Only the first runs without an emulator.

1. **JVM tests (`SafOpsTest`, 35 tests, Robolectric, API 34).** They run `SafOps` against `TestDocumentsProvider` through a real `ContentResolver` with the real `DocumentsContract` code. `RobolectricDocumentsProvider` is a thin wrapper because Robolectric calls the old five-argument `query`, which `DocumentsProvider` rejects. They cover: create, list, stat; names with spaces, dots and Unicode; no overwrite; streaming in 1 MiB chunks; overwrite with truncation; rename in place, move, refusal of move-and-rename, a provider that cannot rename; a provider that adds " (1)" to a taken name; a provider that refuses to delete non-empty folders; case-insensitive names; a revoked grant and an unplugged drive for every operation; messages without a URI; free space; bad locators.
2. **Dart contract on the emulator (`integration_test/folder_access_android_test.dart`).** The `FolderAccess` contract and the `RemoteStorage` contract run through the real platform channel, `SafPlugin` and `SafOps`, against `TestDocumentsProvider`. A tree named `revoked-…` always throws `SecurityException` and one named `unplugged-…` always throws `FileNotFoundException`, so the Dart tests reach the lost-access mapping. The provider is declared in `src/debug/AndroidManifest.xml` only.
3. **Real picker on emulated external storage (`SafPickerTest`, `ManifestPermissionsTest`).** `SafPickerTest` creates `/sdcard/SaveSyncTest/<id>` with a shell command, starts `SafPicker.intent(initial)` from `PickerTestActivity` with `initial` set to that folder, taps "Use this folder" and "Allow" with UI Automator, and then checks: the URI has the form that `compareTreeUris` parses; the grant is in `persistedUriPermissions` with read and write and is dropped by `release`; a fresh `SafOps` (what a restarted app has) works with the URI string alone; create, list, rename, delete on the real external storage provider; a taken name, including one that differs only in case, is refused; a 128 MiB file streams in 1 MiB chunks with an equal SHA-256; overwrite truncates; 2,000 files list and resolve fast (the direct document ID path); free space is reported; a deleted root is `access_lost_unavailable`. `ManifestPermissionsTest` reads the permissions of the installed debug build.

The button texts are those of the AOSP picker on the CI emulator images (API 29, 34). On another picker the texts may differ.

Not covered by any automated test, listed in `docs/manual-tests/folder-access.md`: USB drives, a drive that is unplugged and plugged in again, a process restart (the test checks that a fresh `SafOps` works from the stored string, not that a killed process does), the Flatpak portal and the Steam Deck.

### 10.3 CI

`ci.yml` keeps its jobs. The `build-android` job also runs `./gradlew :app:testDebugUnitTest :app:assembleDebugAndroidTest` (the JVM tests, and a compile check of the emulator tests). A new workflow `android-instrumented.yml` (on pull requests that touch `android/`, `lib/adapters/`, `lib/platform/`, `integration_test/`, `test/fakes/` or the workflow, and on manual dispatch) runs the emulator tests on API 29 and 34 with `reactivecircus/android-emulator-runner` on `ubuntu-latest` with KVM enabled. It is separate so that a flaky emulator does not block the fast checks. A reviewer must look at its result before merging a change to folder access.

## 11. Decisions

- **D1.** New `adapters` layer (section 1.1).
- **D2.** Own Kotlin channel, not a plugin (section 4).
- **D3.** `ByteSink.flush` and `pipeToSink` for back-pressure (section 2).
- **D4.** Symbolic links to folders are neither listed nor followed (section 3.1).
- **D5.** Case-only differences in Linux paths and Android document paths give `unknown` (section 3.4, 7).
- **D6.** `fsync` on close for Linux writes, `FileDescriptor.sync` for Android writes where the stream allows it (section 3.6, 5.5).
- **D7.** Tree URIs and document-portal paths are stored as they are returned. No mapping table, so nothing goes out of date.

Open points for the owner: D4 (should links to folders be an error instead of invisible?) and the Android root-of-volume limit in 5.3 (can only be settled on real hardware).
