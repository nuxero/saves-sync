# Save Sync: Spec Prompts

These are the prompts for creating the specs listed in [requirements.md §8](requirements.md#8-build-plan-specs). Run them in order, one per spec, and finish and review each spec before you start the next. Each prompt names the requirement IDs it covers, so the spec traces back to `docs/requirements.md`.

---

## Spec 1: `project-foundation`

```
Create a spec named "project-foundation" for Save Sync, a Flutter app that syncs
game save folders between Linux and Android. Read docs/requirements.md first; it is
the source of truth.

Goal: set up the project and the core that every later spec builds on. No sync,
no remote I/O, and only a placeholder UI.

Cover:
- A Flutter project targeting Linux desktop (x86_64) and Android (min API 29), with
  a layered structure: domain (models, rules), data (persistence), platform
  (interfaces for later specs) and ui.
- Domain models: DeviceSettings, Remote (types: webdav, storageFolder), Game, and
  SnapshotName. Games reference remotes by ID.
- Naming rules as pure, unit-tested functions:
  - Device name validation (R1.2).
  - Game folder name derived from the label (R3.3), plus the duplicate check per
    remote (R3.5).
  - Snapshot name format and parsing, `YYYY-MM-DD_HH-MM-SS_<device-name>` in UTC
    (R4.1, R10.8), recognizing and ignoring `.partial-` and other non-matching
    names (R5.3), and sort order (R5.4).
- Local config persistence for device settings, remotes (without passwords) and
  games, which survives app updates (R11.4). Pick a storage approach and justify it.
- First-run device name prompt and a settings field to change it (R1.1, R1.3). A
  minimal screen is enough here; the full UI comes in the "controller-ui" spec.
- An operation log, viewable later, capped at 1 MB (R10.5), with a rule that
  passwords and auth headers are never logged (R9.3).
- Interfaces (no implementations yet) that later specs fill in: a folder access
  interface (spec "folder-access"), a remote storage interface (list, create
  folder, upload stream, download stream, rename, delete, stat), and a secret store
  interface (spec "webdav-remote"). Design the remote interface so storage folder
  and WebDAV remotes can both implement it.
- CI (GitHub Actions): analyze, format check, unit tests, and Linux and Android
  debug builds.

Out of scope: real file access, WebDAV, push/pull logic, final UI, packaging.

Write table-driven tests for the naming rules, including edge cases: unicode
labels, labels that become empty, same-second timestamps, and malformed folder names.
```

---

## Spec 2: `folder-access`

```
Create a spec named "folder-access" for Save Sync. Read docs/requirements.md and
the completed "project-foundation" spec first. Implement the folder access
interface and the storage folder remote that project-foundation defined.

Goal: one interface for reading and writing folder trees, with two platform
implementations. It is used for game target folders and for storage folder remotes.

Cover:
- Linux: plain file system paths, chosen with a folder chooser or typed in
  (R2.4). This must work inside a Flatpak sandbox (portal-based folder chooser and
  document portal access) as well as from an AppImage. Explain how access is kept
  across restarts in each case.
- Android: Storage Access Framework tree URIs from the system folder picker, with
  persisted URI permissions (R2.4, R3.6), including USB drives over OTG. No "all
  files access" permission (R9.4). Use a platform channel or a maintained plugin;
  compare the options and choose one.
- Operations: walk a tree recursively (relative paths, sizes), open read and write
  streams, create folders, rename, delete files and folders, and free-space
  query where the platform supports it (R6.4).
- Streaming I/O only; never load whole files into memory (R10.1).
- Detecting lost access and reporting it as a distinct error, so the UI can ask
  the user to pick the folder again (R3.7).
- A folder overlap check between a target folder and a storage folder remote: the
  same folder, or either one inside the other (R3.10). Define how this works for
  Linux paths (resolve symlinks and Flatpak document portal paths first) and for
  Android tree URIs (same volume and document ID prefix). When the app cannot
  compare two folders, report them as overlapping (R3.11).
- The storage folder remote: implement the remote storage interface on top of
  folder access, including rename for the `.partial-` step (R4.3).
- The storage folder part of "Test connection" (R2.5).

Out of scope: WebDAV, push/pull orchestration, UI beyond the picker calls.

Testing: unit tests against a temporary directory on Linux; instrumented tests on
an Android emulator for SAF, including a picked folder on emulated external storage.
Document the manual test steps for a real USB OTG drive.
```

---

## Spec 3: WebDAV remote, split into four specs

Spec 3 is split into four specs so that each one becomes its own reviewable PR. Together they cover what the original `webdav-remote` prompt covered. Build them in order: 3.1 depends only on "project-foundation", so it can also be built in parallel with 3.2. 3.3 and 3.4 build on 3.2.

---

### Spec 3.1: `secret-store`

```
Create a spec named "secret-store" for Save Sync. Read docs/requirements.md and
the completed "project-foundation" spec first. Implement the SecretStore interface
that project-foundation defined (section 6.4 of its design).

Goal: store and read WebDAV passwords securely on both platforms. No WebDAV code
and no UI in this spec.

Cover:
- Android: Android Keystore (R9.1). Use a maintained plugin or a platform channel;
  compare the options and choose one.
- Linux: Secret Service through libsecret (R9.1). Define how the app detects that
  Secret Service is missing or locked, which is common in SteamOS Game Mode.
- Linux fallback: an encrypted file in the config folder in mode 0600 when Secret
  Service is not available (R9.2). Explain where the key comes from, what the
  fallback protects against and what it does not. Report the active backend
  through SecretStore.backend so the UI can show the R9.2 notice later.
- Moving between backends: what happens when Secret Service becomes available
  after passwords were stored in the fallback file, or the other way round.
- Passwords keyed by remote ID; deletePassword is safe when nothing is stored.
- Never write passwords to logs, error messages or exported files (R9.3).
- Wiring: a provider the app can use, following the pattern from "folder-access".

Out of scope: WebDAV, TLS, UI screens.

Testing: a shared SecretStore contract suite that runs against FakeSecretStore and
each real backend; Linux tests against a Secret Service in CI (for example
gnome-keyring in a D-Bus session) and with Secret Service absent, checking that the
fallback file has mode 0600; an instrumented Android emulator test for the Keystore.
```

---

### Spec 3.2: `webdav-remote`

```
Create a spec named "webdav-remote" for Save Sync. Read docs/requirements.md and
the completed "project-foundation" and "folder-access" specs first. Implement the
RemoteStorage interface for WebDAV.

Goal: a WebDAV remote with username and password over HTTPS that behaves like the
storage folder remote from the sync engine's point of view. Only servers with a
certificate the system already trusts are covered here; http:// and self-signed
certificates come in "webdav-tls".

Cover:
- WebDAV operations over RFC 4918, following the mapping in project-foundation
  section 6.2: PROPFIND (depth 0 and depth 1), MKCOL, PUT and GET as streams, MOVE
  without overwrite for the `.partial-` rename, and DELETE (R4.3, R10.7). Choose
  between a maintained Dart WebDAV package and a thin client on an HTTP library,
  and justify the choice for streaming and files up to 4 GB (R10.1).
- Server URL plus optional base path, with correct URL encoding of folder and file
  names, and decoding of the hrefs that PROPFIND returns (R2.3).
- Basic auth over HTTPS. The password is read through the SecretStore interface;
  use FakeSecretStore in tests so this spec does not depend on "secret-store".
- Upload size check after each PUT (R4.4).
- Errors mapped to the StorageException family with plain-language messages and an
  action (R10.4): wrong credentials, server unreachable, no space (507), forbidden,
  not found.
- Transient failures: define which status codes and errors count as transient and
  map them to StorageNetworkError. The retry loop itself (R10.3) belongs to
  "sync-engine", as project-foundation section 6.2 states.
- The WebDAV part of "Test connection" (R2.5): run testRemoteStorage from
  "folder-access" against the WebDAV remote and fix anything it finds.
- Never log passwords or Authorization headers (R9.3).

Out of scope: http:// and self-signed certificates, a second server type, secret
store implementations, push/pull orchestration, UI screens.

Testing: pass the shared RemoteStorage contract suite; integration tests against
rclone serve webdav in a CI container. Include special characters and spaces in
names, a file larger than 2 GB (or a documented streaming test that proves memory
stays flat), and a dropped connection mid-upload.
```

---

### Spec 3.3: `webdav-tls`

```
Create a spec named "webdav-tls" for Save Sync. Read docs/requirements.md and the
completed "project-foundation", "folder-access" and "webdav-remote" specs first.
Add the TLS and plain-HTTP handling that "webdav-remote" left out.

Goal: let users connect to servers on a home network that use http:// or a
self-signed certificate, only after they explicitly accept the risk.

Cover:
- http:// URLs (R2.6): the data the UI needs to warn that the password and save
  data travel unencrypted, and a persisted confirmation per remote. The WebDAV
  remote refuses to send credentials over http:// without that confirmation.
- Self-signed certificates (R2.8): when a connection fails because the certificate
  is not trusted, return its SHA-256 fingerprint and subject so the UI can ask the
  user. Once the user trusts it, pin that fingerprint per remote and accept only
  that certificate. Define what happens when the server's certificate changes.
- The new persisted fields bump schemaVersion with a migration, as
  project-foundation requires.
- Make sure every connection the WebDAV remote opens, including streaming uploads
  and downloads, applies the same trust rule.
- Never log passwords or Authorization headers (R9.3).

Out of scope: UI screens (the UI spec shows the warning and trust prompts), client
certificates, a custom CA store.

Testing: integration tests against a WebDAV container with a self-signed
certificate: untrusted is rejected, the pinned fingerprint is accepted, a changed
certificate is rejected. A test against an http:// server with and without the
confirmation. Migration tests for the config schema bump.
```

---

### Spec 3.4: `webdav-compat`

```
Create a spec named "webdav-compat" for Save Sync. Read docs/requirements.md and
the completed "project-foundation", "folder-access", "webdav-remote" and
"webdav-tls" specs first.

Goal: prove the WebDAV remote works with more than one server implementation
(R10.7), and fix the differences between servers that this finds.

Cover:
- Add at least one more server to CI next to rclone serve webdav, such as Nextcloud
  or Apache mod_dav, and run the RemoteStorage contract suite and testRemoteStorage
  against every server.
- Known differences to check and handle: href formats in PROPFIND responses
  (absolute URL or path, encoded or not), trailing slashes on folders, status codes
  for MKCOL on an existing folder and MOVE onto an existing target, missing
  getcontentlength on folders, Nextcloud's remote.php/dav base path, and servers
  that reject chunked PUT.
- A compatibility table in the docs: which servers are tested in CI, and which are
  listed in R10.7 but only checked by hand (ownCloud, nginx dav-ext, Synology),
  with manual test steps for them.

Out of scope: new features in the WebDAV remote beyond compatibility fixes,
push/pull orchestration, UI screens.

Testing: the same suites run as a CI matrix over all containerized servers,
including special characters in names and the dropped-connection test from
"webdav-remote".

---

## Spec 4: `sync-engine`

```
Create a spec named "sync-engine" for Save Sync. Read docs/requirements.md and
the completed "project-foundation", "folder-access", "secret-store",
"webdav-remote", "webdav-tls" and "webdav-compat" specs first. The engine uses
only the folder access and remote storage interfaces, so it works the same for
both remote types.

Goal: push, pull, snapshot listing, local backups and retention, with the safety
rules from the requirements. No UI work; expose an API the UI can call and observe.

Cover:
- Push (R4): name the snapshot, upload the full tree into `.partial-<name>`, check
  sizes, rename, and handle the empty-folder warning (R4.5), clock warning (R4.6),
  name collision (R4.7), progress and cancel (R4.8), cleanup on failure (R4.9),
  and read-only access to the target folder (R4.10).
- Snapshot listing (R5.1–R5.5): parse, filter, sort, default to the newest, and
  get file count and size, loaded after the list when that is slow.
- Pull (R5.6–R5.13), in this order (R5.9): run the folder overlap check from
  "folder-access" (R3.10), list the snapshot's files on the remote and compute a
  plan (files to overwrite, add, delete), get the user's confirmation, download to
  a temporary folder in app storage and check it, back up the target, apply as an
  exact copy, restore from the backup if applying fails, and record the applied
  snapshot. Run the overlap check before push and backup restore too.
- Local backups (R6): store, keep the newest N per game, restore with the same
  rules as a pull, and check free space first (R6.4).
- Remote retention (R7): after a successful push, keep the new snapshot plus the
  newest N−1 others, even when the new one sorts oldest because of clock skew
  (R7.2); write this selection as a pure, unit-tested function; delete a single snapshot, and list and delete partial snapshots
  older than 24 hours.
- Operation model: one operation at a time per game; progress as a stream (files
  and bytes); cancel tokens; results and errors as typed values the UI can show
  (R10.4); entries written to the operation log (R10.5).
- Interruption behavior (R10.6): define what state the remote, temporary folders
  and target folder are left in if the app is killed at each step, and how the
  next start cleans up.
- Confirmations (R4.5, R4.6, R5.9) are returned to the caller as decisions to make;
  the engine never shows UI itself.

Out of scope: screens and widgets, packaging.

Testing: unit tests with in-memory fakes of both interfaces, including injected
failures at every step of push and pull; integration tests with a temporary-folder
storage folder remote and a containerized WebDAV server. Include a 10,000-file
snapshot (R10.2).
```

---

## Spec 5: `controller-ui`

```
Create a spec named "controller-ui" for Save Sync. Read docs/requirements.md and
all completed specs first ("project-foundation", "folder-access", "secret-store",
"webdav-remote", "webdav-tls", "webdav-compat", "sync-engine"). Build the full UI
on top of the sync engine API.

Goal: a UI that works fully with a gamepad on a SteamOS-like Linux system and an
Android handheld, and also with touch, mouse and keyboard (R8).

Cover:
- Screens: first run (device name), game list (with last push and pull times,
  R8.6), game detail (push, pull, backups, settings), add and edit game (label
  with live folder name preview R3.4, remote, target folder picker, retention N,
  rename warning R3.9), remote list and add and edit (WebDAV and storage folder
  forms, test connection, http warning, certificate trust), snapshot picker for
  pull (newest selected by default, R5.1–R5.2), pull confirmation with the
  overwrite, add and delete counts (R5.9), progress with cancel, local backups
  list with restore, partial snapshot cleanup, settings, and log viewer.
- Controller navigation: D-pad and stick focus movement, A confirm, B back,
  shoulder buttons for tabs, always-visible focus (R8.1, R8.3). Describe how
  gamepad input reaches Flutter on Linux (SDL or evdev through a plugin or
  platform channel) and on Android (key events), and verify on Steam Input in Game
  Mode, where the controller may appear as a virtual gamepad or as keyboard and
  mouse.
- Text entry with a controller (R8.5): Steam's on-screen keyboard in Game Mode
  where it can be triggered, the Android IME, and a built-in on-screen keyboard as
  a fallback.
- Layout for 1280×800 and Android handheld landscape resolutions (R8.8);
  fullscreen in Game Mode and windowed in Desktop Mode (R8.4).
- Local times everywhere (R8.7); plain-language errors with an action (R10.4);
  "needs attention" state for lost folder access (R3.7).
- At most two inputs from the game list to push or pull (R8.6).

Out of scope: changes to sync engine behavior, packaging.

Testing: widget tests driving every screen with simulated D-pad and button events
only, golden tests at 1280×800 and one Android handheld resolution, and a manual
test checklist for Steam Deck–style Game Mode and a real Android handheld.
```

---

## Spec 6: `packaging`

```
Create a spec named "packaging" for Save Sync. Read docs/requirements.md and all
completed specs first. Produce installable builds for both platforms and a release
workflow.

Cover:
- Flatpak (R11.1): manifest, runtime choice, and the smallest set of
  permissions needed: network, portals for folder access, Secret Service over
  D-Bus, and gamepad device access. Justify each permission and confirm that
  folder access from the "folder-access" spec works under these permissions.
- AppImage (R11.1): build, bundled libraries, and behavior when libsecret is
  missing (fallback from R9.2).
- Steam setup (R11.2): user-facing instructions and, if practical, a helper that
  adds Save Sync as a non-Steam game with the right launch options for Game Mode
  fullscreen; recommended Steam Input layout.
- Android (R11.3): release signing with keys kept in CI secrets, not in the
  repo; versioning; signed APK output; minimal permissions (R9.4).
- Config survival across updates on both platforms (R11.4), including Flatpak
  data paths and Android app data.
- GitHub Actions release workflow: on a version tag, build the Flatpak bundle,
  AppImage and signed APK, and attach them to a GitHub release with checksums.
- An install and update guide for each platform in the README.

Out of scope: app store publishing (Flathub, Google Play, F-Droid). Note what
would be needed later.

Testing: install and launch smoke tests in CI where possible; a manual checklist
for a clean install, an update that keeps config, and Game Mode launch.
```
