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
  map them to StorageNetworkError. The retry loop itself (R10.3) belongs to the
  sync engine ("snapshot-listing"), as project-foundation section 6.2 states.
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
```

---

## Spec 4: sync engine, split into five specs

Spec 4 is split into five specs so that each one becomes its own reviewable PR. Together they cover what the original `sync-engine` prompt covered. Build them in order. Each one reads all the completed specs before it.

Rules that apply to all five:
- The engine uses only the folder access and remote storage interfaces, so it works the same for both remote types.
- No UI work. Expose an API the UI can call and observe. Confirmations are returned to the caller as decisions to make; the engine never shows UI itself.
- Testing uses in-memory fakes of both interfaces with injected failures at every step, plus integration tests with a temporary-folder storage folder remote and a containerized WebDAV server from "webdav-compat".

---

### Spec 4.1: `snapshot-listing`

```
Create a spec named "snapshot-listing" for Save Sync. Read docs/requirements.md
and all completed specs first ("project-foundation", "folder-access",
"secret-store", "webdav-remote", "webdav-tls", "webdav-compat").

Goal: list a game's snapshots on its remote, and set up the shared pieces that the
later sync engine specs build on. No push or pull yet. No UI work; expose an API
the UI can call and observe.

Cover:
- Building a RemoteStorage from a Remote model (storage folder or WebDAV, with the
  password from the secret store). "folder-access" left this to the sync engine.
- A retry helper for transient failures: 3 attempts with increasing delays,
  retrying StorageNetworkError only (R10.3). Later specs reuse it.
- Snapshot listing (R5.1–R5.5): list the game folder, parse names with the
  SnapshotName rules, ignore `.partial-` and non-matching names, sort, default to
  the newest, and report "no snapshots" as its own result.
- File count and total size per snapshot, loaded after the list when that is slow,
  with cancel when the user leaves the list.
- A missing game folder on the remote counts as "no snapshots", not an error.
- Errors as typed values the UI can show (R10.4) and entries in the operation log
  (R10.5).

Out of scope: push, pull, backups, retention, UI screens.

Testing: unit tests with in-memory fakes, including injected failures and retries;
integration tests with a temporary-folder storage folder remote and a
containerized WebDAV server. Include a remote with 10,000 files across snapshots
(R10.2) and folders that look like snapshots but are not.
```

---

### Spec 4.2: `push`

```
Create a spec named "push" for Save Sync. Read docs/requirements.md and all
completed specs first, including "snapshot-listing". The engine uses only the
folder access and remote storage interfaces, so it works the same for both remote
types.

Goal: push a game's target folder to its remote as a new snapshot, and define the
operation model that pull and restore reuse. No UI work; expose an API the UI can
call and observe.

Cover:
- Operation model: one operation at a time per game; progress as a stream (files
  and bytes); cancel tokens; results and errors as typed values the UI can show
  (R10.4); entries written to the operation log (R10.5). Confirmations are
  returned to the caller as decisions to make; the engine never shows UI itself.
- Run the folder overlap check from "folder-access" before anything else (R3.10).
- Push (R4): name the snapshot, upload the full tree into `.partial-<name>`, check
  sizes, rename, and handle the empty-folder warning (R4.5), clock warning using
  the newest snapshot from "snapshot-listing" (R4.6), name collision (R4.7),
  progress and cancel (R4.8), cleanup on failure (R4.9), and read-only access to
  the target folder (R4.10).
- Interruption behavior (R10.6): define what state the remote is left in if the
  app is killed at each step of a push. Add a startup recovery step that later
  specs extend.

Out of scope: remote retention after push (spec "remote-retention"), pull,
backups, UI screens.

Testing: unit tests with in-memory fakes of both interfaces, including injected
failures at every step of push; integration tests with a temporary-folder storage
folder remote and a containerized WebDAV server. Include a 10,000-file push
(R10.2) and a cancel mid-upload.
```

---

### Spec 4.3: `remote-retention`

```
Create a spec named "remote-retention" for Save Sync. Read docs/requirements.md and
all completed specs first, including "snapshot-listing" and "push".

Goal: keep each game's remote folder from filling up, and let the user clean up by
hand. No UI work; expose an API the UI can call and observe.

Cover:
- After a successful push, keep the new snapshot plus the newest N−1 others, even
  when the new one sorts oldest because of clock skew (R7.1, R7.2). Write this
  selection as a pure, unit-tested function. A retention failure does not turn a
  successful push into a failed one; define how it is reported.
- Delete a single snapshot (R7.3). The confirmation is returned to the caller.
- List partial snapshots older than 24 hours, using the time in the partial name,
  and delete them (R7.4).
- Use the operation model and retry helper from the earlier specs, and write
  entries to the operation log (R10.5).

Out of scope: pull, backups, UI screens.

Testing: table-driven tests for the selection function (N of 1, N larger than the
count, the new snapshot sorting oldest, same-second timestamps from two devices);
unit tests with fakes, including a delete that fails partway; integration tests
with both remote types.
```

---

### Spec 4.4: `pull`

```
Create a spec named "pull" for Save Sync. Read docs/requirements.md and all
completed specs first, including "snapshot-listing" and "push". The engine uses
only the folder access and remote storage interfaces.

Goal: apply a snapshot to a game's target folder safely, with a local backup
first. No UI work; expose an API the UI can call and observe.

Cover:
- Pull (R5.6–R5.13), in this order (R5.9): run the folder overlap check (R3.10),
  list the snapshot's files on the remote and compute a plan (files to overwrite,
  add, delete) as a pure, unit-tested function, return the plan for the user's
  confirmation, download to a temporary folder in app storage and check it, back
  up the target, apply as an exact copy, restore from the backup if applying
  fails, and record the applied snapshot.
- Local backups as far as pull needs them (R6.1, R6.2, R6.4): store the backup in
  app-private storage, keep the newest N per game, and check free space for the
  backup and the download before changing anything.
- Design the apply-as-exact-copy step so "backup-restore" can reuse it.
- Use the operation model from "push": progress, cancel during the download
  (R5.12), typed results and operation log entries.
- Interruption behavior (R10.6): define what state the temporary folder, the
  backups and the target folder are left in if the app is killed at each step,
  and extend the startup recovery step to clean up.

Out of scope: restoring a backup on user request (spec "backup-restore"), UI
screens.

Testing: unit tests with in-memory fakes, including injected failures at every
step of pull (download, backup, apply partway); integration tests with both remote
types. Include a 10,000-file snapshot (R10.2), not enough free space, and a
target folder with files the snapshot does not contain.
```

---

### Spec 4.5: `backup-restore`

```
Create a spec named "backup-restore" for Save Sync. Read docs/requirements.md and
all completed specs first, including "pull".

Goal: let the user undo a pull by restoring a local backup. No UI work; expose an
API the UI can call and observe.

Cover:
- List a game's local backups with their time, file count and size.
- Restore a backup into the target folder with the same rules as a pull (R6.3):
  folder overlap check first (R3.10), a plan to confirm, a backup of the current
  target, the exact-copy step from "pull", and rollback if applying fails.
- Free-space check before changing anything (R6.4).
- Delete a game's local backups when the game is deleted (R3.8).
- Use the operation model, typed results and operation log entries from the
  earlier specs.

Out of scope: UI screens.

Testing: unit tests with fakes, including a restore that fails partway and rolls
back; a test that restoring does not push the backup count past N; an integration
test on a temporary folder.
```

---

## Spec 5: controller UI, split into six specs

Spec 5 is split into six specs so that each one becomes its own reviewable PR. Together they cover what the original `controller-ui` prompt covered. Build them in order. Each one reads all the completed specs before it.

Rules that apply to all six:
- Every screen works fully with a gamepad on a SteamOS-like Linux system and an Android handheld, and also with touch, mouse and keyboard (R8).
- Screens use the focus system, layout rules and error display from "ui-shell". Local times everywhere (R8.7); plain-language errors with an action (R10.4).
- No changes to sync engine behavior.
- Testing: widget tests that drive each screen with simulated D-pad and button events only, golden tests at 1280×800 and one Android handheld resolution, and new items in the manual test checklist from "ui-shell".

---

### Spec 5.1: `ui-shell`

```
Create a spec named "ui-shell" for Save Sync. Read docs/requirements.md and all
completed specs first (spec 1, 2, 3.1–3.4 and 4.1–4.5).

Goal: the app frame and input handling that every screen builds on. Only
placeholder screens; the real screens come in later specs.

Cover:
- App shell: navigation between screens, B to go back, shoulder buttons for tabs
  where tabs exist (R8.1).
- Controller navigation: D-pad and stick focus movement, A confirm, always-visible
  focus (R8.1, R8.3), alongside touch, mouse and keyboard (R8.2). Describe how
  gamepad input reaches Flutter on Linux (SDL or evdev through a plugin or
  platform channel) and on Android (key events), and verify on Steam Input in Game
  Mode, where the controller may appear as a virtual gamepad or as keyboard and
  mouse.
- Layout for 1280×800 and Android handheld landscape resolutions (R8.8);
  fullscreen in Game Mode and windowed in Desktop Mode (R8.4).
- Shared building blocks: local time formatting (R8.7), an error display with a
  plain-language message and an action (R10.4), a confirmation dialog for the
  engine's decisions, and a progress view with cancel.

Out of scope: text entry (spec "text-entry"), real screens, changes to sync engine
behavior, packaging.

Testing: widget tests for focus movement with simulated D-pad and button events
only; golden tests of the shell and building blocks at 1280×800 and one Android
handheld resolution; a manual test checklist for Steam Deck-style Game Mode and a
real Android handheld, which later specs add to.
```

---

### Spec 5.2: `text-entry`

```
Create a spec named "text-entry" for Save Sync. Read docs/requirements.md and all
completed specs first, including "ui-shell".

Goal: let the user type with a controller (R8.5), and use it on the screens that
already exist.

Cover:
- Steam's on-screen keyboard in Game Mode where it can be triggered, the Android
  IME, and a built-in on-screen keyboard as a fallback. Define how the app picks
  one.
- A text field component that opens the right keyboard on A and keeps focus
  visible.
- Rebuild the first-run device name screen and the device name setting from
  "project-foundation" with it (R1.1–R1.3).

Out of scope: other screens, changes to sync engine behavior.

Testing: widget tests that enter a device name with simulated D-pad and button
events only, including invalid characters; golden tests at both resolutions;
manual checklist items for Steam's keyboard in Game Mode and the Android IME.
```

---

### Spec 5.3: `remotes-ui`

```
Create a spec named "remotes-ui" for Save Sync. Read docs/requirements.md and all
completed specs first, including "ui-shell" and "text-entry".

Goal: the screens to manage remotes.

Cover:
- Remote list, and add and edit forms for WebDAV and storage folder remotes
  (R2.1–R2.4), using the folder picker from "folder-access".
- Test connection with a result per step (R2.5).
- The http:// warning and confirmation (R2.6) and the certificate trust prompt
  with fingerprint (R2.8), using the data from "webdav-tls".
- The notice when passwords are kept in the encrypted fallback file (R9.2).
- Deleting a remote that games still use: list those games and confirm (R2.7).

Out of scope: game screens, changes to sync engine behavior.

Testing: widget tests driving every screen with simulated D-pad and button events
only, including a failed connection test and an untrusted certificate; golden
tests at both resolutions.
```

---

### Spec 5.4: `games-ui`

```
Create a spec named "games-ui" for Save Sync. Read docs/requirements.md and all
completed specs first, including "remotes-ui".

Goal: the main screen and the screens to manage games.

Cover:
- Game list with last push and pull times (R8.6, R5.13). This is the main screen.
- Game detail, with the entry points for push, pull, backups and settings. Push
  and pull are placeholders until "sync-ui", but must be reachable in at most two
  inputs from the game list (R8.6).
- Add and edit game: label with live folder name preview (R3.4), duplicate check
  (R3.5), remote, target folder picker, folder overlap check on save (R3.10),
  remote retention N (R7.1), local backup count (R6.2), and the rename warning
  (R3.9).
- Deleting a game (R3.8).
- The "needs attention" state for lost folder access, with a way to pick the
  folder again (R3.7).

Out of scope: push and pull flows, changes to sync engine behavior.

Testing: widget tests driving every screen with simulated D-pad and button events
only, including an overlapping folder and a label that becomes empty; golden
tests at both resolutions.
```

---

### Spec 5.5: `sync-ui`

```
Create a spec named "sync-ui" for Save Sync. Read docs/requirements.md and all
completed specs first, including "games-ui".

Goal: the push and pull flows.

Cover:
- Push: the empty-folder and clock confirmations (R4.5, R4.6), progress with files
  and bytes and cancel (R4.8), and the result.
- Snapshot picker for pull: newest selected by default, local date and time,
  device name, file count and size loaded after the list (R5.1–R5.2), and the
  "no snapshots" state (R5.5).
- Pull confirmation with the overwrite, add and delete counts (R5.9), progress
  with cancel during the download (R5.12), and the result, including a rollback
  after a failed apply (R5.11).
- Not enough free space, with how much is needed (R6.4).
- Push and pull in at most two inputs from the game list (R8.6).

Out of scope: backups, snapshot deletion, partial cleanup, changes to sync engine
behavior.

Testing: widget tests driving every flow with simulated D-pad and button events
only, including cancel and failure results; golden tests at both resolutions;
manual checklist items for a push and pull between a Linux device and an Android
handheld.
```

---

### Spec 5.6: `maintenance-ui`

```
Create a spec named "maintenance-ui" for Save Sync. Read docs/requirements.md and
all completed specs first, including "sync-ui".

Goal: the remaining screens for cleanup, recovery and diagnostics.

Cover:
- Local backups list with restore, using the same confirmation and progress views
  as pull (R6.3).
- Delete a single snapshot from the snapshot list, after confirmation (R7.3).
- Partial snapshots older than 24 hours, with delete (R7.4).
- Log viewer (R10.5).
- The settings screen, gathering the device name and any app-wide settings.

Out of scope: changes to sync engine behavior, packaging.

Testing: widget tests driving every screen with simulated D-pad and button events
only; golden tests at both resolutions; a final pass over the manual test
checklist for Steam Deck-style Game Mode and a real Android handheld.
```

---

## Spec 6: packaging, split into five specs

Spec 6 is split into five specs so that each one becomes its own reviewable PR. Together they cover what the original `packaging` prompt covered. 6.1, 6.2 and 6.3 can be built in any order. 6.4 needs at least one Linux build, and 6.5 comes last.

Rules that apply to all five:
- Read docs/requirements.md and all completed specs first.
- Configuration survives app updates (R11.4). Each spec shows this for its own format.
- Each spec adds its install and update guide to the README.
- Out of scope everywhere: app store publishing (Flathub, Google Play, F-Droid). Note what would be needed later.
- Testing: install and launch smoke tests in CI where possible, and a manual checklist for a clean install, an update that keeps config, and (on Linux) a Game Mode launch.

---

### Spec 6.1: `flatpak`

```
Create a spec named "flatpak" for Save Sync. Read docs/requirements.md and all
completed specs first.

Goal: an installable Flatpak bundle of the Linux build (R11.1).

Cover:
- Manifest and runtime choice, building the Flutter Linux release inside the
  Flatpak build.
- The smallest set of permissions needed: network, portals for folder access,
  Secret Service over D-Bus, and gamepad device access. Justify each permission
  and confirm that folder access from the "folder-access" spec and the secret
  store from "secret-store" work under these permissions.
- Config survival across updates (R11.4), including Flatpak data paths.
- A CI job that builds the bundle.
- The Flatpak install and update guide in the README.

Out of scope: AppImage, Steam setup, the release workflow, Flathub publishing (note
what would be needed later).

Testing: install and launch smoke test of the bundle in CI; a manual checklist for
a clean install, an update that keeps config, folder picking through the portal,
and a Game Mode launch.
```

---

### Spec 6.2: `appimage`

```
Create a spec named "appimage" for Save Sync. Read docs/requirements.md and all
completed specs first.

Goal: an AppImage of the Linux build that runs without changes to the read-only
system partition (R11.1).

Cover:
- Build tool choice and the libraries to bundle, and which ones must come from the
  host system. Target SteamOS and common desktop distributions.
- Behavior when libsecret or the Secret Service is missing: the encrypted file
  fallback from "secret-store" (R9.2).
- Gamepad input from "ui-shell" working from the AppImage.
- Config survival across updates (R11.4): where config lives, and that replacing
  the AppImage file keeps it.
- A CI job that builds the AppImage.
- The AppImage install and update guide in the README.

Out of scope: Flatpak, Steam setup, the release workflow.

Testing: a CI smoke test that launches the AppImage on a clean container image; a
manual checklist for a clean install on SteamOS, an update that keeps config, and
a run without Secret Service.
```

---

### Spec 6.3: `android-release`

```
Create a spec named "android-release" for Save Sync. Read docs/requirements.md
and all completed specs first.

Goal: a signed APK for sideloading on Android 10 (API 29) and later (R11.3).

Cover:
- Release signing with keys kept in CI secrets, not in the repo, and how a
  maintainer creates and backs up the key. Explain why losing the key blocks
  updates.
- Versioning: how the app version maps to versionName and versionCode.
- The smallest set of permissions (R9.4): list every permission in the merged
  manifest, including ones added by plugins, and justify or remove each.
- Config survival across updates (R11.4): Android app data, kept folder
  permissions from "folder-access", and Keystore entries from "secret-store".
- A CI job that builds the signed APK.
- The Android install and update guide in the README.

Out of scope: Linux builds, the release workflow, Google Play and F-Droid (note
what would be needed later).

Testing: a CI check of the merged manifest permissions; an install and launch
smoke test on an emulator; a manual checklist for a clean install, an update over
an older signed APK that keeps config and folder access, and a real Android
handheld.
```

---

### Spec 6.4: `steam-setup`

```
Create a spec named "steam-setup" for Save Sync. Read docs/requirements.md and all
completed specs first, including "flatpak" or "appimage".

Goal: let users add Save Sync to Steam as a non-Steam game and use it in Game Mode
(R11.2).

Cover:
- User-facing instructions for the Flatpak and the AppImage, with the launch
  options for fullscreen in Game Mode (R8.4).
- If practical, a helper that adds Save Sync as a non-Steam game. Explain how it
  edits Steam's shortcuts file, what happens while Steam is running, and how to
  undo it. If it is not practical, explain why.
- A recommended Steam Input layout that matches the controls from "ui-shell"
  (R8.1), and how a user applies it.
- The Steam section of the README.

Out of scope: Steam store publishing, the release workflow.

Testing: unit tests for the helper if there is one, against sample shortcuts
files; a manual checklist for adding the app, launching it in Game Mode, using it
with the recommended layout, and switching back to Desktop Mode.
```

---

### Spec 6.5: `release-workflow`

```
Create a spec named "release-workflow" for Save Sync. Read docs/requirements.md
and all completed specs first, including "flatpak", "appimage", "android-release"
and "steam-setup".

Goal: one GitHub Actions workflow that publishes a release from a version tag.

Cover:
- On a version tag, build the Flatpak bundle, AppImage and signed APK with the CI
  jobs from the earlier specs, and attach them to a GitHub release with checksums.
- Fail the release when the tag does not match the app version.
- Release notes: where they come from.
- Secrets the workflow needs, and that they are not available to pull requests
  from forks.
- A short release guide for maintainers in the README or docs.

Out of scope: app store publishing (Flathub, Google Play, F-Droid). Note what
would be needed later.

Testing: a dry run of the workflow on a test tag or in a fork; a check that the
checksums match the attached files; a manual checklist for installing each
artifact from the release page.
```
