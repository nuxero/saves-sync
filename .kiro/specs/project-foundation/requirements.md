# Requirements: project-foundation

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). This spec sets up the project and the core that specs 2 to 6 build on. It has no sync logic, no remote I/O and only a placeholder UI.

## Scope

In scope: project setup, layered structure, domain models, naming rules, config persistence, operation log, first-run device name and settings field, interfaces for later specs, CI.

Out of scope: real file access (spec `folder-access`), WebDAV and secret storage implementations (`webdav-remote`), push, pull, backups and retention (`sync-engine`), final UI (`controller-ui`), packaging (`packaging`).

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### F1. Project and layers

**User story:** As a developer, I want a Flutter project with clear layers so that later specs add code without restructuring.

1.1 THE project SHALL be a Flutter app targeting Linux desktop (x86_64) and Android with a minimum SDK of 29. It SHALL NOT include other platform folders. (Traces to: 3.1, 11.3)
1.2 THE code under `lib/` SHALL be split into four layers: `domain` (models and rules), `data` (persistence), `platform` (interfaces for later specs) and `ui`.
1.3 THE `domain` layer SHALL NOT import Flutter, `dart:io`, or any other layer. THE `data` and `platform` layers SHALL import only `domain`. Only `ui` and the app entry point SHALL wire layers together.
1.4 A unit test SHALL fail the build WHEN a file breaks rule 1.3.

### F2. Domain models

**User story:** As a developer, I want plain, immutable models so that every spec shares one definition of a device, remote, game and snapshot.

2.1 THE domain layer SHALL define `DeviceSettings` (device name, which is null until the user sets it).
2.2 THE domain layer SHALL define `Remote` with an ID, a user-visible name and a type of `webdav` or `storageFolder`. A WebDAV remote SHALL hold server URL, optional base path and username. A storage folder remote SHALL hold an opaque folder locator (a path or an Android tree URI). (Traces to: 2.1 to 2.4)
2.3 THE `Remote` model SHALL have no password field. (Traces to: 9.1)
2.4 THE domain layer SHALL define `Game` with an ID, label, remote ID, target folder locator and an optional "keep last N snapshots" value. A game SHALL reference its remote only by ID. (Traces to: 3.2, 7.1)
2.5 THE domain layer SHALL define `SnapshotName` with a UTC timestamp (second precision) and a device name.
2.6 ALL models SHALL be immutable, with value equality and JSON conversion for the persisted ones (`DeviceSettings`, `Remote`, `Game`).

### F3. Device name rule

**User story:** As a user, I want clear feedback when I type a device name.

3.1 THE `normalizeDeviceName` function SHALL convert the letters `A-Z` to lowercase and SHALL NOT trim, remove or convert any other character. Conversion SHALL be ASCII-only so that every Dart runtime gives the same result. (Traces to: 1.2)
3.2 THE `validateDeviceName` function SHALL accept a name of 1 to 24 characters from `a-z`, `0-9` and `-`, after normalization, and SHALL return a typed error (empty, too long, invalid characters) with a plain-language message otherwise. (Traces to: 1.2)
3.3 THE invalid-characters message SHALL name the offending characters. Characters that are invisible or look like a space (zero-width, no-break space, controls, combining marks, byte order mark) SHALL be shown by code point, such as `U+200B`.
3.4 Both functions SHALL be pure.

### F4. Game folder name rule

**User story:** As a user, I want the same label to give the same remote folder on both devices.

4.1 THE `gameFolderName` function SHALL apply, in order: trim spaces, lowercase, replace each run of characters other than `a-z` and `0-9` with one `-`, remove `-` at the start and end. (Traces to: 3.3)
4.2 THE function SHALL give identical results on every device and Dart version. Lowercasing SHALL therefore be ASCII-only (see design, "Decisions to confirm").
4.3 THE `validateGameLabel` function SHALL reject a label whose game folder name is empty, and a label whose game folder name equals that of another game on the same remote. WHEN editing a game, it SHALL ignore that game itself. Games on other remotes SHALL NOT conflict. (Traces to: 3.5)
4.4 THE rejection result SHALL say which rule failed and, for duplicates, which game conflicts.
4.5 THE `folderNameChanges` function SHALL report whether a label edit changes the game folder name, for the rename warning in later specs. (Traces to: 3.9)

### F5. Snapshot name rule

**User story:** As a developer, I want one place that creates and recognizes snapshot folder names.

5.1 THE `SnapshotName.format` function SHALL produce `YYYY-MM-DD_HH-MM-SS_<device-name>` from the timestamp converted to UTC, dropping fractions of a second. The name SHALL contain only `0-9`, `a-z`, `-` and `_`. (Traces to: 4.1, 10.8)
5.2 THE `SnapshotName.tryParse` function SHALL return a `SnapshotName` only for a name that matches the format exactly, has a real calendar date and time (no month 13, no 30 February, no second 60), and has a valid device name. Any other input, including the empty string, SHALL return null and SHALL NOT throw. (Traces to: 5.3)
5.3 THE parser SHALL treat names starting with `.partial-` as non-snapshots. A separate `PartialSnapshot.tryParse` function SHALL recognize `.partial-<snapshot name>` and return the inner `SnapshotName`. (Traces to: 4.3, 5.3, 7.4)
5.4 `format` and `tryParse` SHALL round-trip for every valid input.
5.5 THE `compareSnapshots` function SHALL order by timestamp, then by device name, ascending. A `sortNewestFirst` helper SHALL return the reverse order. Two snapshots with equal timestamp and device name SHALL compare as equal. (Traces to: 5.4)
5.6 THE `filterSnapshots` function SHALL take folder names, return the parsed snapshots and ignore partial and non-matching names. (Traces to: 5.3)

### F6. Config persistence

**User story:** As a user, I want my settings, remotes and games to stay after I update the app.

6.1 THE app SHALL persist device settings, remotes and games in local storage. Passwords SHALL NOT be persisted there. (Traces to: 9.1, 11.4)
6.2 THE storage location SHALL be the platform's per-app persistent data directory, which survives app updates on Android and in Flatpak and AppImage. (Traces to: 11.4)
6.3 THE config file SHALL carry a schema version. THE loader SHALL migrate older versions and SHALL refuse, without overwriting, a file with a newer version than the app knows.
6.4 WHEN the config file is missing, THE app SHALL start with empty config (first run).
6.5 WHEN the config file is unreadable or corrupt (including model data that does not decode), THE app SHALL keep a copy named `config.json.corrupt-<UTC timestamp>`, log the event, and start with empty config. WHEN the copy cannot be made, THE app SHALL NOT start with empty config and SHALL report the error, so that the original file is never overwritten.
6.6 WRITES SHALL be atomic: a crash during a write SHALL leave either the old file or the new file, never a partial one.
6.7 THE config repository SHALL serialize concurrent writes, and every write SHALL use its own temporary file, so that two app instances cannot corrupt the file.
6.8 THE config repository SHALL be defined as an interface in `domain` and implemented in `data`, and an in-memory implementation SHALL exist for tests.
6.9 EVERY new persisted field SHALL come with a `schemaVersion` bump and a migration, so that an older app refuses the file instead of erasing the new fields.

### F7. Operation log

**User story:** As a user, I want a record of what the app did so that I can find out why something failed.

7.1 THE app SHALL append one entry per operation event with a UTC time, level, operation name, message and optional string fields. (Traces to: 10.5)
7.2 THE log file SHALL stay under 1,000,000 bytes. WHEN an append would exceed that, THE logger SHALL drop the oldest entries first, whole entries only. (Traces to: 10.5)
7.3 THE logger SHALL expose a read API returning entries newest first, for the log viewer in `controller-ui`.
7.4 THE logger SHALL redact before writing: values of fields named like `password`, `authorization`, `cookie`, `token` or `secret` (case-insensitive), `Authorization` and `Proxy-Authorization` header lines in free text, and the `user:password@` part of URLs. (Traces to: 9.3)
7.5 THE logger SHALL write the same redacted text it was given to any secondary sink (such as console). Nothing SHALL be printed unredacted.
7.6 A logging failure (disk full, unwritable file) SHALL NOT throw into the calling operation.
7.7 Concurrent appends SHALL NOT interleave or corrupt entries.
7.8 EACH encoded entry SHALL fit within the smaller of 8,192 bytes and half of the cap; longer messages and fields SHALL be shortened. Redaction SHALL run before any shortening.
7.9 WHEN the log file ends in a half-written line, THE logger SHALL start the next entry on a new line.

### F8. First run and settings screens

**User story:** As a user, I want to name my device when I first start the app and change it later.

8.1 WHEN the app starts and no device name is saved, THE app SHALL show only a device name screen and no other screen until a valid name is saved. (Traces to: 1.1)
8.2 THE device name screen SHALL show the validation message while the user types, convert uppercase input to lowercase, and disable the save action while the name is invalid. (Traces to: 1.2)
8.3 AFTER a valid name is saved, THE app SHALL show a placeholder home screen with a way to open settings.
8.4 THE settings screen SHALL show the current device name in an editable field with the same validation, and a save action. (Traces to: 1.3)
8.5 THE change SHALL be stored and SHALL NOT alter any existing snapshot or game. There are none yet; the rule applies to later specs. (Traces to: 1.3)
8.6 THE screens SHALL use standard Flutter focusable widgets, so that `controller-ui` can add gamepad navigation without rewriting them.

### F9. Interfaces for later specs

**User story:** As a developer of later specs, I want the contracts fixed now so that the storage folder and WebDAV remotes are interchangeable.

9.1 THE `platform` layer SHALL define a `FolderAccess` interface for reading and writing local folder trees (implemented in `folder-access`). It SHALL cover: walk a tree, open a read stream, open a write stream, create folder, rename, delete, and free-space query.
9.2 THE `platform` layer SHALL define a `RemoteStorage` interface with: list, create folder, upload stream, download stream, rename, delete and stat. (Traces to: 2.2, 4.3, 5.1)
9.3 THE `RemoteStorage` interface SHALL use one path type relative to the remote's base path, no URLs and no platform paths, so that both remote types implement it.
9.4 THE `RemoteStorage` interface SHALL stream data (`Stream<List<int>>`) in both directions and SHALL take the file length on upload. (Traces to: 10.1)
9.5 THE `RemoteStorage` interface SHALL support cancellation and progress callbacks on transfers. (Traces to: 4.8, 5.12)
9.6 THE `RemoteStorage` interface SHALL report failures with a typed exception hierarchy (`StorageException`, shared with `FolderAccess`: not found, already exists, access lost, authentication, network, other) carrying a plain-language message and no secrets. Rename SHALL NOT overwrite an existing destination. (Traces to: 3.7, 4.7, 10.4)
9.7 THE `platform` layer SHALL define a `SecretStore` interface keyed by remote ID with read, write and delete of a password, and a property telling which backend is in use, so the app can show the file-fallback notice. (Traces to: 9.1, 9.2)
9.8 THE interfaces SHALL have no implementation in this spec. Each SHALL be documented with the spec that implements it, and a test double SHALL exist for each in `test/` to prove the interface is usable.

### F10. CI

**User story:** As a developer, I want every push checked automatically.

10.1 A GitHub Actions workflow SHALL run on pull requests and on pushes to `main`.
10.2 THE workflow SHALL run `flutter analyze` with fatal infos, `dart format --set-exit-if-changed`, and `flutter test`.
10.3 THE workflow SHALL build a Linux debug bundle and an Android debug APK.
10.4 THE workflow SHALL pin the Flutter version, and the build jobs SHALL run after the check job passes.

### F11. Naming-rule tests

**User story:** As a developer, I want table-driven tests so that rule changes are visible in review.

11.1 EACH naming rule (F3, F4, F5) SHALL have table-driven unit tests, one row per case, with a description per row.
11.2 THE tests SHALL include at least: unicode labels (accents, CJK, emoji, combining marks, full-width digits, Turkish dotted İ, Kelvin sign), labels that become empty (spaces only, punctuation only, non-Latin only), same-second timestamps (equal and different devices), timestamps with fractions and non-UTC input, and malformed folder names (wrong separators, missing parts, bad dates, uppercase device, over-long device, trailing slash, `.partial-` forms, nested partial prefix).
11.3 THE tests SHALL include a property-style round-trip test over generated valid names.
