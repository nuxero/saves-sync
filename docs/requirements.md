# Save Sync: Requirements

Working name: **Save Sync**. The name is a placeholder.

## 1. Purpose

Save Sync moves game save data between a Linux laptop running a SteamOS-like environment and an Android handheld. The user exports saves from a game into a folder. On that device, the user **pushes** the folder to an external location (a WebDAV server or a storage folder such as an SSD). On the other device, the user **pulls** the data from the external location into a local folder and imports it into the game.

The user starts every sync by hand. The app never syncs automatically.

## 2. Glossary

| Term | Meaning |
|---|---|
| Device | One installation of Save Sync. Each device has its own configuration. |
| Device name | A short, user-set name for the device, such as `laptop` or `handheld`. |
| Game | A user-defined entry identified by a label. |
| Label | The display name of a game, such as "Hades". |
| Game folder name | The folder name derived from the label and used on the remote. |
| Target folder | The local folder the game exports saves to and imports saves from. It is set per game and per device. |
| Remote | An external location: either a WebDAV server or a storage folder. |
| Storage folder remote | A folder on local or attached storage, such as a USB SSD or a mounted drive. |
| Snapshot | A full copy of a target folder, stored on the remote in a folder named with a timestamp. |
| Snapshot name | `YYYY-MM-DD_HH-MM-SS_<device-name>`, with the time in UTC. |
| Partial snapshot | A snapshot upload in progress, stored as `.partial-<snapshot name>`. |
| Local backup | A copy of a target folder that the app makes on the device before a pull overwrites it. |

## 3. Scope

### 3.1 In scope

- Platforms: Linux desktop (x86_64, SteamOS-like, both Game Mode and Desktop Mode) and Android.
- Remotes: WebDAV with username and password, and storage folder remotes.
- Manual push and pull for one game at a time.
- Picking a snapshot to pull, with the newest one as the default.
- Local backups before a pull, and restoring from them.
- Optional per-game limit on how many snapshots the remote keeps.
- Controller, touch, keyboard and mouse input.

### 3.2 Out of scope

- Automatic or background sync, and file watching.
- Merging or diffing save files.
- Detecting games or save paths automatically, or presets per game.
- Exporting or importing saves inside the games themselves.
- Windows, macOS and iOS.
- Cloud providers other than WebDAV, such as Google Drive or Dropbox.
- Encrypting snapshot contents on the remote.
- Sharing configuration between devices. Each device is configured on its own.
- Manifests, checksum indexes or other metadata files on the remote.

## 4. Remote layout

```
<remote base path>/
  <game folder name>/
    2025-01-12_14-30-05_handheld/   # snapshot: full copy of the target folder
    2025-01-14_21-02-47_laptop/
    .partial-2025-01-15_08-00-00_laptop/   # in-progress or failed push, ignored by pull
```

- A snapshot folder contains the target folder's files and subfolders with the same relative paths. It contains no other files.
- The app recognizes a snapshot only by its folder name. It stores no extra metadata on the remote.

## 5. Functional requirements

Each requirement uses EARS wording: "WHEN <trigger>, THE app SHALL <response>".

### R1. Device settings

**User story:** As a user, I want to name each device so that I can tell which device created each snapshot.

1.1 WHEN the app starts for the first time, THE app SHALL ask for a device name before any other setup.
1.2 THE app SHALL accept device names of 1 to 24 characters made of lowercase letters `a-z`, digits and `-`. It SHALL convert uppercase letters to lowercase and reject other characters with a clear message.
1.3 THE app SHALL let the user change the device name later in settings. The change SHALL apply only to future snapshots.

### R2. Remote management

**User story:** As a user, I want to set up one or more remotes so that games can push to and pull from them.

2.1 THE app SHALL let the user add, edit and delete remotes. Each remote SHALL have a user-visible name.
2.2 THE app SHALL support two remote types: WebDAV, and storage folder.
2.3 WHEN the user adds a WebDAV remote, THE app SHALL ask for the server URL, an optional base path, a username and a password.
2.4 WHEN the user adds a storage folder remote, THE app SHALL let the user pick the folder. On Linux the app SHALL use a folder chooser or accept a typed path. On Android it SHALL use the system folder picker and keep access to the folder across restarts. This includes USB drives connected over OTG.
2.5 THE app SHALL offer a "Test connection" action for each remote. The test SHALL check that the app can list, create, write, rename and delete inside the base path, and SHALL clean up after itself.
2.6 WHEN the user saves a WebDAV remote with an `http://` URL, THE app SHALL warn that the password and save data travel unencrypted, and SHALL ask the user to confirm.
2.7 WHEN the user deletes a remote that games still use, THE app SHALL list those games and ask the user to confirm. It SHALL NOT delete anything on the remote itself.
2.8 THE app SHALL accept self-signed TLS certificates only when the user explicitly trusts that certificate for that remote.

### R3. Game management

**User story:** As a user, I want to add a game with a label, a remote and a target folder so that I can push and pull its saves.

3.1 THE app SHALL let the user add, edit and delete games.
3.2 THE app SHALL require each game to have a label, a remote and a target folder.
3.3 THE app SHALL derive the game folder name from the label with a fixed rule that gives the same result on every device. The rule is: trim spaces, lowercase, replace each run of characters other than `a-z` and `0-9` with a single `-`, and remove `-` at the start and end.
3.4 THE app SHALL show the game folder name while the user edits the label. This lets the user check that both devices point at the same remote folder.
3.5 THE app SHALL reject a label whose game folder name is empty, or the same as another game's on the same remote.
3.6 WHEN the user picks a target folder on Android, THE app SHALL use the system folder picker and keep access to the folder across restarts.
3.7 WHEN the app no longer has access to a target folder or a storage folder remote, THE app SHALL mark the game as needing attention and ask the user to pick the folder again.
3.8 WHEN the user deletes a game, THE app SHALL delete only the local configuration and local backups for it. It SHALL NOT delete the target folder or any data on the remote.
3.9 WHEN the user renames a label in a way that changes the game folder name, THE app SHALL warn that the game will no longer see snapshots stored under the old folder name.
3.10 THE app SHALL reject a game whose target folder and storage folder remote overlap: the same folder, the target folder inside the remote, or the remote inside the target folder. THE app SHALL check this when the user saves the game and again before each push, pull and backup restore, because folders can change after setup. WHEN the check fails, THE app SHALL stop before reading or writing anything and tell the user which folders overlap.
3.11 WHEN the app cannot decide whether two folders overlap, such as two Android system-picker folders whose locations it cannot compare, THE app SHALL treat them as overlapping.

### R4. Push

**User story:** As a user, I want to push a game's target folder to its remote as a new dated snapshot, so that my other device can pull it.

4.1 WHEN the user starts a push, THE app SHALL name the snapshot with the current UTC time and the device name, in the format `YYYY-MM-DD_HH-MM-SS_<device-name>`.
4.2 THE app SHALL copy every file and subfolder of the target folder, with the same relative paths and exact bytes.
4.3 THE app SHALL upload into `.partial-<snapshot name>` first. WHEN all files have been copied and checked, it SHALL rename that folder to `<snapshot name>`.
4.4 AFTER uploading each file, THE app SHALL check that the size on the remote matches the local size. WHEN a size differs, the push SHALL fail.
4.5 WHEN the target folder is empty, THE app SHALL warn the user and ask for confirmation before pushing.
4.6 WHEN the newest snapshot on the remote is newer than the push time, THE app SHALL warn that a device clock may be wrong and ask for confirmation.
4.7 WHEN a snapshot with the same name already exists, THE app SHALL fail the push without overwriting it.
4.8 THE app SHALL show progress (files done out of total, and bytes done out of total) and let the user cancel.
4.9 WHEN a push fails or the user cancels it, THE app SHALL try to delete the partial snapshot and SHALL report what happened. The app SHALL never rename a partial snapshot that is incomplete.
4.10 THE app SHALL NOT change the target folder during a push.

### R5. Pull

**User story:** As a user, I want to pull the newest snapshot by default, or pick an older one, into my target folder.

5.1 WHEN the user opens pull for a game, THE app SHALL list the snapshots in that game's remote folder, newest first. The list SHALL show each snapshot's local date and time, source device name, file count and total size.
5.2 THE app SHALL select the newest snapshot by default. The user SHALL be able to pick any other snapshot.
5.3 THE app SHALL ignore folders whose names start with `.partial-` and folders whose names do not match the snapshot name format.
5.4 THE app SHALL sort snapshots by the timestamp part of the name. WHEN two timestamps are equal, it SHALL sort by device name.
5.5 WHEN no snapshots exist, THE app SHALL say so and SHALL NOT change the target folder.
5.6 BEFORE changing the target folder, THE app SHALL download the whole snapshot into a temporary folder in app storage and check the file sizes.
5.7 BEFORE changing the target folder, THE app SHALL make a local backup of it (see R6).
5.8 THE app SHALL make the target folder an exact copy of the snapshot. It SHALL add and overwrite files from the snapshot and delete local files and folders that the snapshot does not contain.
5.9 BEFORE downloading, THE app SHALL list the snapshot's files on the remote, compare them with the target folder, and show the user the snapshot it will apply and how many local files it will overwrite, add and delete. It SHALL download only after the user confirms. The pull order is: check folder overlap (R3.10), list the snapshot, confirm, download and check (R5.6), back up (R5.7), apply (R5.8).
5.10 WHEN the download fails or the user cancels during the download, THE app SHALL leave the target folder unchanged and delete the temporary folder.
5.11 WHEN copying into the target folder fails partway, THE app SHALL restore the target folder from the local backup it just made, and report the result.
5.12 THE app SHALL show progress and let the user cancel during the download step.
5.13 AFTER a pull, THE app SHALL record which snapshot it applied and when, and show it on the game screen.

### R6. Local backups

**User story:** As a user, I want the app to back up my local saves before a pull so that I can undo a pull.

6.1 THE app SHALL store local backups in app-private storage, one set per game.
6.2 THE app SHALL keep the 3 newest local backups per game by default. The user SHALL be able to set a value from 1 to 20.
6.3 THE app SHALL let the user restore a local backup into the target folder. The restore SHALL follow the same exact-copy and backup-first rules as a pull.
6.4 WHEN the device does not have enough free space for the backup and the download, THE app SHALL stop before changing anything and say how much space it needs.

### R7. Remote retention

**User story:** As a user, I want to limit how many snapshots each game keeps on the remote so that the remote doesn't fill up.

7.1 Each game SHALL have a "keep last N snapshots" setting. The default SHALL be "keep all".
7.2 WHEN N is set and a push succeeds, THE app SHALL keep the snapshot just pushed plus the newest N−1 other snapshots of that game, and delete the rest. This holds even when the new snapshot sorts as the oldest, for example after the user confirms a clock warning (R4.6). The app SHALL never delete the snapshot just pushed.
7.3 THE app SHALL let the user delete a single snapshot from the snapshot list, after confirmation.
7.4 THE app SHALL list partial snapshots older than 24 hours and let the user delete them.

### R8. User interface and input

**User story:** As a user, I want to use the app with a controller on both devices, because I mostly use it in a handheld or Game Mode setup.

8.1 THE app SHALL be fully usable with a gamepad only: D-pad or left stick to move, A to confirm, B to go back, and the shoulder buttons to switch tabs where tabs exist.
8.2 THE app SHALL also support touch, mouse and keyboard.
8.3 THE app SHALL always show which element has focus.
8.4 On Linux, THE app SHALL run fullscreen in Game Mode and in a window in Desktop Mode.
8.5 THE app SHALL provide an on-screen way to enter text with a controller, such as the platform's on-screen keyboard where available.
8.6 THE main screen SHALL list games with each game's last push time and last pull time. Push and pull SHALL be reachable in at most two inputs from that list.
8.7 THE app SHALL show times in the device's local time zone.
8.8 THE app SHALL work at 1280×800 and at common Android handheld resolutions, in landscape.

### R9. Security and privacy

9.1 THE app SHALL store WebDAV passwords in the platform's secure storage. On Android this is the Android Keystore. On Linux it is the Secret Service (the D-Bus API that libsecret also uses).
9.2 WHEN the Secret Service is not available on Linux, THE app SHALL store passwords in an encrypted file in its config folder, readable only by the user (mode 0600), and SHALL tell the user it is doing so.
9.3 THE app SHALL never write passwords or authorization headers to logs, error messages or exported files.
9.4 THE app SHALL request only the Android permissions it needs. It SHALL use folder access granted through the system picker, and SHALL NOT request "all files access".
9.5 THE app SHALL send no data anywhere except the configured remotes.

### R10. Reliability and errors

10.1 THE app SHALL stream file transfers rather than holding whole files in memory. It SHALL handle single files up to 4 GB.
10.2 THE app SHALL handle snapshots of up to 10,000 files.
10.3 WHEN a network request fails, THE app SHALL retry it up to 3 times with increasing delays, then fail the operation.
10.4 THE app SHALL show errors in plain language with the action the user can take, such as "Check your Wi-Fi" or "Pick the target folder again".
10.5 THE app SHALL write a local log of operations (what ran, when, and the result) that the user can view in the app. The app SHALL keep the log under 1 MB.
10.6 WHEN the app closes or the device sleeps during a push, the remote SHALL be left with at most a partial snapshot. WHEN this happens during a pull download, the target folder SHALL stay unchanged.
10.7 THE app SHALL work with WebDAV servers that implement RFC 4918 `PROPFIND`, `MKCOL`, `PUT`, `GET`, `MOVE` and `DELETE`. These include Nextcloud, ownCloud, Apache mod_dav, nginx with the dav-ext module, rclone serve webdav and Synology.
10.8 THE app SHALL keep snapshot names valid on exFAT, FAT32, ext4 and NTFS. They SHALL contain no colons or other characters those file systems reject.

### R11. Packaging and installation

11.1 THE Linux build SHALL ship as a Flatpak and as an AppImage. Both SHALL run without changes to the read-only system partition.
11.2 THE Linux build SHALL include instructions for adding the app to Steam as a non-Steam game, so it can be launched in Game Mode.
11.3 THE Android build SHALL ship as a signed APK for sideloading. The minimum supported version SHALL be Android 10 (API 29).
11.4 Configuration SHALL survive app updates on both platforms.

## 6. Technical decisions

| Decision | Choice | Reason |
|---|---|---|
| Framework | Flutter (Dart) | One codebase for Android and Linux desktop. It has mature packages for WebDAV, secure storage and file pickers, and its focus system supports controller navigation. |
| Snapshot time | UTC in the name, local time in the UI | Names sort correctly across time zones and daylight-saving changes. |
| Push integrity | Upload to `.partial-*`, then rename | A failed push never looks like a valid snapshot, and the remote needs no manifest. |
| Pull mode | Exact copy, backed up first | The target folder matches the snapshot exactly, and the user can undo the pull. |
| Remote retention | Keep all by default | Deleting snapshots is hard to undo, so it is opt-in per game. |

## 7. Assumptions and open points

- Clocks on both devices are set automatically (NTP). R4.6 catches large clock errors but not small ones.
- The user never pushes from both devices within the same second. R5.4 still gives a consistent order if this happens.
- Snapshot file count and size (R5.1) come from listing the snapshot folder on the remote. On large snapshots over slow WebDAV, the app may load these values after showing the list.
- The app does not preserve file modification times. Games that depend on file times may need a change to R4.2.

## 8. Build plan: specs

Build the specs in this order. Each spec depends on the ones before it. The prompts to create them are in [spec-prompts.md](spec-prompts.md).

| # | Spec | Covers | Depends on |
|---|---|---|---|
| 1 | `project-foundation` | Flutter project for Linux and Android, app structure, config storage, device settings, game and remote data models, label and snapshot naming rules, logging, CI with tests | — |
| 2 | `folder-access` | Reading and writing target folders and storage folder remotes on Linux (paths) and Android (system folder picker, kept permissions), behind one interface | 1 |
| 3.1 | `secret-store` | Secure password storage: Android Keystore, Linux Secret Service, encrypted file fallback | 1 |
| 3.2 | `webdav-remote` | WebDAV remote behind the same remote interface over HTTPS, error mapping, connection test | 1, 2 |
| 3.3 | `webdav-tls` | `http://` confirmation, trusted self-signed certificates pinned per remote | 1, 2, 3.2 |
| 3.4 | `webdav-compat` | CI against more than one WebDAV server, server-specific fixes, compatibility table | 1, 2, 3.2, 3.3 |
| 4.1 | `snapshot-listing` | Remote from config, retry helper, snapshot listing with file count and size | 1–3 |
| 4.2 | `push` | Operation model (one at a time, progress, cancel, typed results), push with all its checks, startup recovery | 1–3, 4.1 |
| 4.3 | `remote-retention` | Keep last N after push, delete a snapshot, clean up old partial snapshots | 1–3, 4.1, 4.2 |
| 4.4 | `pull` | Pull plan, download and check, local backup before apply, exact copy, rollback | 1–3, 4.1, 4.2 |
| 4.5 | `backup-restore` | List and restore local backups with the pull rules | 1–3, 4.1–4.4 |
| 5.1 | `ui-shell` | App frame, controller navigation and focus, layouts, fullscreen in Game Mode, shared error, confirmation and progress views | 1–4 |
| 5.2 | `text-entry` | On-screen text entry with a controller, first-run and device name screens | 1–4, 5.1 |
| 5.3 | `remotes-ui` | Remote screens, test connection, http warning, certificate trust | 1–4, 5.1, 5.2 |
| 5.4 | `games-ui` | Game list, game detail, add and edit game, needs attention | 1–4, 5.1–5.3 |
| 5.5 | `sync-ui` | Push and pull flows, snapshot picker, confirmations, progress | 1–4, 5.1–5.4 |
| 5.6 | `maintenance-ui` | Backups and restore, snapshot and partial cleanup, log viewer, settings | 1–4, 5.1–5.5 |
| 6.1 | `flatpak` | Flatpak bundle, minimal permissions, config across updates | 1–5 |
| 6.2 | `appimage` | AppImage, bundled libraries, Secret Service fallback | 1–5 |
| 6.3 | `android-release` | Signed APK, versioning, minimal permissions, config across updates | 1–5 |
| 6.4 | `steam-setup` | Non-Steam game setup, Game Mode launch options, Steam Input layout | 1–5, 6.1 or 6.2 |
| 6.5 | `release-workflow` | Tag-triggered GitHub release with all builds and checksums | 1–5, 6.1–6.4 |
