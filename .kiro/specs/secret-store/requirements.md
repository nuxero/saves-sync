# Requirements: secret-store

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed spec `project-foundation` defined the `SecretStore` interface and `SecretBackend` enum in `lib/platform/secret_store.dart` (its design section 6.4) and `FakeSecretStore` in `test/fakes/`. This spec implements the interface for Android and Linux.

## Scope

In scope: `SecretStore` implementations (Android Keystore, Linux Secret Service, Linux encrypted file), backend detection and selection on Linux, moving passwords between the Linux backends, the exceptions the store throws, the Riverpod provider and `main.dart` wiring, tests, and documentation of what the file fallback does and does not protect.

Out of scope: WebDAV (`webdav-remote`), TLS, any screen (`controller-ui` shows the R9.2 notice and the "re-enter password" prompt; this spec only provides the data it needs), calling `deletePassword` when a remote is deleted (the UI spec that deletes remotes does that), Flatpak and AppImage build files (`packaging`; this spec states what the build must grant or bundle).

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### SS1. One interface, one implementation per platform

**User story:** As a developer, I want one `SecretStore` for both platforms, so that WebDAV code never knows where a password lives.

1.1 THE app SHALL use `AndroidSecretStore` on Android and `LinuxSecretStore` on Linux. Code outside `lib/adapters/` and `main.dart` SHALL use only the `SecretStore` interface. (Traces to: 9.1)
1.2 THE `SecretStore` interface SHALL keep `backend`, `readPassword`, `writePassword` and `deletePassword` unchanged. THE only change in `lib/platform/` SHALL be a new `SecretStoreException` family (SS8). `FakeSecretStore` SHALL be updated only if the contract suite needs it.
1.3 THE platform to use SHALL be chosen once at start-up in `main.dart` and given to the app through a Riverpod `secretStoreProvider` that tests override, as `folderAccessProvider` is. (Traces to: 9.1)
1.4 `createSecretStore` SHALL be called after the app data folder is resolved and SHALL finish its first backend check before `runApp`, so that `backend` is correct on the first frame.

### SS2. Behavior every backend shares

**User story:** As a developer, I want every backend to behave the same, so that one contract suite proves them all.

2.1 Passwords SHALL be keyed by the remote ID. Two IDs SHALL never read each other's password.
2.2 `readPassword` SHALL return null when no password is stored for the ID. It SHALL NOT throw for that case.
2.3 `writePassword` SHALL replace an existing password for the same ID. A password SHALL be any string, including the empty string, non-ASCII text, and text up to 4,096 UTF-16 code units. A password SHALL be read back exactly as written, with no trimming or normalization.
2.4 `deletePassword` SHALL do nothing, and SHALL NOT throw, when no password is stored. WHEN it returns, `readPassword` for that ID SHALL return null.
2.5 A password SHALL survive an app restart: a new store instance on the same storage SHALL read what the old one wrote.
2.6 Operations SHALL be safe to start concurrently. The result SHALL be as if they ran one at a time in the order started.
2.7 THE remote ID SHALL be treated as opaque text. IDs containing spaces, `/` or non-ASCII characters SHALL work.
2.8 THE `SecretStore` doc comment SHALL say that `backend` describes the backend the next write goes to, and that it can change between calls on Linux (SS6).

### SS3. Android Keystore

**User story:** As an Android user, I want my WebDAV password protected by the device's hardware-backed key store.

3.1 `AndroidSecretStore` SHALL encrypt each password with AES-256-GCM using a key generated inside the Android Keystore (`AndroidKeyStore` provider). The key SHALL be non-exportable. The app SHALL NOT hold key bytes. (Traces to: 9.1)
3.2 THE encrypted values SHALL be kept in a file in the app's no-backup folder (`Context.noBackupFilesDir`), so that Android Auto Backup never copies ciphertext to a place the key does not follow. THE entry for an ID SHALL be authenticated with the ID as associated data, so that moving a ciphertext to another ID makes it unreadable.
3.3 THE implementation SHALL be a platform channel written in Kotlin in this repository, not a third-party plugin (decision D1). It SHALL use no storage permission and no network permission. (Traces to: 9.4)
3.4 `backend` SHALL be `SecretBackend.keystore` and SHALL never change.
3.5 WHEN the key is gone or unusable (for example after a restore to another device) or an entry fails authentication, `readPassword` SHALL throw `SecretUnreadable`. IT SHALL NOT return null and SHALL NOT delete the entry. `writePassword` for that ID SHALL replace the entry, creating a new key when the old key is gone. (Traces to: 10.4)
3.6 THE merged Android manifest SHALL gain no permission from this spec. The existing manifest permission test SHALL keep passing.

### SS4. Linux Secret Service

**User story:** As a Linux user, I want my password in the desktop keyring when there is one.

4.1 `SecretServiceStore` SHALL talk to the Secret Service API (`org.freedesktop.secrets`) over the D-Bus session bus, using the `dbus` package that `folder-access` already depends on. It SHALL link no native library (decision D2). (Traces to: 9.1)
4.2 Each password SHALL be an item in the default collection (alias `default`) with the attributes `xdg:schema = dev.hectorzelaya.save_sync.RemotePassword` and `remote-id = <id>`. THE label SHALL be `Save Sync remote password`. THE label and attributes SHALL NOT contain the remote name, host or user name.
4.3 THE implementation SHALL NOT create a collection and SHALL NOT change any item that lacks the `xdg:schema` attribute above.
4.4 THE state of the Secret Service SHALL be one of `available`, `locked` or `missing`, found as follows. `missing`: no session bus address, no owner for `org.freedesktop.secrets` after D-Bus activation, no default collection, or no reply within 3 seconds. `locked`: the default collection's `Locked` property is true and an unlock was not completed. `available`: the default collection exists and is unlocked.
4.5 WHEN the state is `locked`, THE store SHALL ask the Secret Service to unlock the collection with a prompt at most once per app run, waiting at most 5 seconds (a constructor parameter) for the user, and SHALL NOT prompt again until `retryUnlock()` is called. Every other check SHALL read the `Locked` property without a prompt, so that an unlock done elsewhere is noticed. (Decision D3.)
4.6 THE state check SHALL run before each operation, SHALL reuse the result for at most 2 seconds, and SHALL finish within one 3 second deadline for the whole check (not per call), not counting the wait for the user. Closing the bus connection SHALL also be bounded. WHEN `Item.Delete` returns a prompt, the delete SHALL NOT count as done. WHEN a call fails with `org.freedesktop.Secret.Error.IsLocked`, the store SHALL throw `SecretStoreLocked`, and with a service-gone error `SecretStoreUnavailable`.
4.7 THE store SHALL use the `plain` session algorithm (decision D4) and SHALL close the session after each operation.
4.8 THE store SHALL use only the Secret Service. It SHALL NOT read or write the fallback file. (Selection is SS6.)

### SS5. Linux encrypted file fallback

**User story:** As a SteamOS Game Mode user, I want my password stored on the device even when no keyring is running, and I want to know what that protects.

5.1 `EncryptedFileSecretStore` SHALL keep all passwords in one file, `secrets.enc`, in the app data folder, and its key in a second file, `secrets.key`, in the same folder. BOTH files SHALL have mode 0600 and the folder SHALL be created with mode 0700 when this spec creates it. (Traces to: 9.2)
5.2 THE key SHALL be 32 random bytes from the operating system's secure random source, created on first write, never derived from the machine, the user name or anything a user types (decision D5). THE file SHALL be AES-256-GCM, with a fresh random 12-byte nonce for every write and a format version in the file header that the reader checks.
5.3 THE file SHALL hold all IDs and passwords inside the encrypted part, so that the file does not reveal how many remotes exist or what their IDs are.
5.4 Writes SHALL be atomic: write a temporary file in the same folder with mode 0600 set before any secret is written to it, flush, then rename over the old file. A crash SHALL leave either the old file or the new file, never a partial one.
5.5 WHEN a file is found with a mode wider than 0600, THE store SHALL tighten it to 0600 before reading it and SHALL log `secrets.permissions_fixed` with the file name (not the content).
5.6 WHEN `secrets.enc` is missing, the store SHALL be empty. WHEN `secrets.enc` exists but `secrets.key` is missing, or authentication fails, or the header or version is unknown, `readPassword` SHALL throw `SecretUnreadable` and SHALL NOT change either file. `writePassword` and `deletePassword` SHALL then move `secrets.enc` to `secrets.enc.unreadable` (replacing an older one), log `secrets.unreadable`, and continue with an empty file, so that a stale entry cannot become readable again later. (Decision D5.)
5.7 THE Linux runner starts independent app processes (`G_APPLICATION_NON_UNIQUE`), so every change to `secrets.enc`, `secrets.key` and `secrets.index`, and every operation of `LinuxSecretStore`, SHALL run while holding an exclusive lock on `secrets.lock` in the same folder (mode 0600). Temporary files SHALL have unique names, and stale ones SHALL be removed under the lock. File system errors SHALL be thrown as `SecretStoreFailure` (SS7.2). (A first draft said two instances were unsupported. That was wrong.)
5.8 `backend` SHALL be `SecretBackend.encryptedFile`.
5.9 THE documentation SHALL state what the fallback protects against and what it does not (design section 5.4), in plain language that the UI spec can reuse for the R9.2 notice.

### SS6. Choosing a backend and moving between backends on Linux

**User story:** As a Linux user, I want my passwords to keep working when the keyring appears or disappears, and to end up in the keyring when one is available.

6.1 `LinuxSecretStore` SHALL combine `SecretServiceStore` and `EncryptedFileSecretStore`. `backend` SHALL be `libsecret` WHEN the last state check found the Secret Service `available`, and `encryptedFile` otherwise. (Traces to: 9.2)
6.2 WHEN the Secret Service is `available`, `writePassword` SHALL write to it, read the item back to confirm, and then remove that ID from the file. IF the Secret Service write or the read-back fails, THE store SHALL write to the file instead and SHALL NOT report an error. IF the removal from the file fails, `writePassword` SHALL throw `SecretStoreFailure`, because a stale file entry would win a later read (6.4).
6.3 WHEN the Secret Service is `locked` or `missing`, `writePassword` SHALL write to the file.
6.4 `readPassword` SHALL check the file first and the Secret Service second. WHEN the file cannot be read, `readPassword` SHALL throw `SecretUnreadable` for every ID instead of returning a keyring value that the file may have replaced, until a write or delete sets the file aside. THE rule is: a password in the file is always newer than one in the Secret Service, because a write that reaches the Secret Service removes the file entry (6.2).
6.5 WHEN `readPassword` finds no entry in the file and the Secret Service is `locked` or `missing`, THE result SHALL depend on whether a password might be in the keyring. THE store SHALL keep a marker for this: after any successful Secret Service write it SHALL add the ID to `secrets.index` (not secret; lists of IDs in the app data folder, mode 0600). WHEN the ID is in the index, `readPassword` SHALL throw `SecretStoreLocked` if the Secret Service is `locked` and `SecretStoreUnavailable` if it is `missing` (the password is in the keyring, which cannot be reached now). OTHERWISE it SHALL return null.
6.6 WHEN the Secret Service is `available` and the file holds entries, THE store SHALL move them: for each entry write it to the Secret Service, read it back, add the ID to the index, remove it from the file. THE move SHALL run in `initialize()` and before any later operation that finds the Secret Service `available`. WHEN it runs in `initialize()`, neither it nor the pending deletes SHALL prompt, and WHEN either finds the keyring locked or gone, `backend` SHALL change to `encryptedFile`. WHEN an entry cannot be moved, it SHALL stay in the file and the move SHALL be retried at the next check. WHEN the file has no entries left, THE store SHALL delete `secrets.enc` and `secrets.key`. (Traces to: 9.1)
6.7 THE store SHALL NEVER copy a password from the Secret Service into the file on its own. THE moves go from the file to the Secret Service only.
6.8 `deletePassword` SHALL remove the ID from the file and the index and, WHEN the Secret Service is `available`, delete the item. WHEN the Secret Service cannot be reached, THE call SHALL still succeed, and the ID SHALL be recorded in `secrets.index` as a pending delete. THE keyring item SHALL be removed at the next check that finds the Secret Service `available`, before any read or move. Until then `readPassword` SHALL return null for the ID, and a new write for the ID SHALL cancel the pending delete. (An earlier draft left the item as an orphan; that would have made a deleted password readable again when the keyring returned.)
6.9 THE store SHALL expose `retryUnlock()` and `initialize()` (SS1.4) for the UI and `main.dart`. Neither is part of the `SecretStore` interface.
6.10 THE state transitions SHALL be written as a table in the design and each row SHALL have a test.

### SS7. No secrets in logs, errors or files

**User story:** As a user, I want to know that my password never appears anywhere I might copy from.

7.1 NO password SHALL appear in any log line, exception message, `toString`, `cause` or debug output from this spec's code. (Traces to: 9.3)
7.2 `SecretStoreException` messages SHALL be fixed text. They SHALL NOT contain the remote ID, a file path, a D-Bus object path or an item label.
7.3 THE code SHALL log only event names and the backend name, through the existing `OperationLog` (for example `secrets.backend_changed`, `secrets.moved`, `secrets.unreadable`). THE log fields SHALL never carry an ID, a password or a path.
7.4 THE plain-text password SHALL exist in memory only as a Dart `String` returned to the caller or received from it. THE code SHALL NOT put it in a `Uint8List` kept in a field, a cache, or a static.
7.5 NEITHER `secrets.enc` NOR the Secret Service item attributes NOR the Android file SHALL contain the password in plain text. A test SHALL search the raw bytes.
7.6 THE app data folder is where the config export (a later spec) reads from. THE design SHALL list the secret files (`secrets.enc`, `secrets.key`, `secrets.index`, and the temporary and `.unreadable` variants) by name so that the export spec excludes them. (Traces to: 9.3)

### SS8. Errors

**User story:** As the UI developer, I want errors I can show and act on.

8.1 `lib/platform/` SHALL gain a sealed `SecretStoreException` with a plain-language `message` and an optional `cause`, and these subtypes: `SecretStoreLocked` (the keyring is locked and the user did not unlock it; action: unlock it or re-enter the password), `SecretStoreUnavailable` (SS6.5), `SecretUnreadable` (SS3.5, SS5.6; action: enter the password again), and `SecretStoreFailure` (anything else). (Traces to: 10.4)
8.2 `SecretStoreLocked` and `SecretStoreUnavailable` SHALL be thrown only by reads that cannot be answered (SS6.5). Writes and deletes never throw them, because writes fall back to the file (SS6.3) and deletes succeed anyway (SS6.8).
8.3 THE `message` of each subtype SHALL name the action the user can take.

### SS9. Tests

9.1 A shared `secretStoreContract` suite (SS2) SHALL run against `FakeSecretStore`, `EncryptedFileSecretStore`, `SecretServiceStore` (against a real keyring in CI), `LinuxSecretStore`, and `AndroidSecretStore` in the instrumented tests. (Traces to: 9.1)
9.2 LINUX tests SHALL run in CI in two jobs: with `gnome-keyring` started in a D-Bus session and unlocked, and with no D-Bus session and no keyring. THE second job SHALL check that `backend` is `encryptedFile` and that `secrets.enc` and `secrets.key` have mode 0600. (Traces to: 9.2)
9.3 UNIT tests SHALL cover, without a real keyring, with a pure-Dart fake `org.freedesktop.secrets` on a private bus (the pattern of `portal_dbus_test.dart`): state detection for every SS4.4 case, the prompt rules (SS4.5), and every row of the transition table (SS6.10).
9.4 A leak test SHALL write a sentinel password, run every operation including every failure path, and check that the sentinel is absent from the log file, all exception texts and the raw bytes of every file and fake item (SS7).
9.5 FILE tests SHALL cover: mode 0600 on both files and on the temporary file before it holds data, mode tightening, atomic replace after a simulated crash between write and rename, wrong key, missing key, corrupt header, higher format version, truncated file, tampered ciphertext, and the move to `.unreadable` on the next write.
9.6 AN instrumented test on the Android emulator SHALL run the contract against the real Keystore, and SHALL check that deleting the key makes `readPassword` throw `SecretUnreadable` and that `writePassword` then recovers. JVM tests (Robolectric) SHALL cover the file format and error mapping with a software AES key in place of the Keystore, because Robolectric has no Keystore.
9.7 THE layer test SHALL keep passing. `flutter analyze --fatal-infos` and `dart format` SHALL pass.

### SS10. Documentation

10.1 `docs/secrets.md` SHALL describe the backends, the selection and move rules, the fallback's protection and limits, what Flatpak must grant (`--talk-name=org.freedesktop.secrets`) and what AppImage and Steam Deck users can expect, and the file names the export must skip.
10.2 `docs/manual-tests/secret-store.md` SHALL describe how to test with KDE Wallet (Secret Service bridge) and GNOME Keyring on a desktop, in SteamOS Game Mode, in a Flatpak, and on a real Android device.
10.3 THE README SHALL list the new dependency (`cryptography`) and the new files.
