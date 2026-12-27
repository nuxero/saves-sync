# Design: secret-store

Section numbers here are referred to by `tasks.md`. Requirement IDs (SS1 to SS10) refer to `requirements.md`.

## 1. Project layout

```
lib/
  platform/
    secret_store.dart                    # unchanged interface; doc comment on `backend` (SS2.8)
    secret_exception.dart                # NEW: SecretStoreException family (SS8)
  adapters/
    secret_services.dart                 # NEW: createSecretStore(dir, log) picks the implementation
    android_secret_store.dart            # NEW: MethodChannel client
    linux_secret_store.dart              # NEW: selection and moves (section 6)
    secret_service_store.dart            # NEW: Secret Service over D-Bus (section 4)
    encrypted_file_secret_store.dart     # NEW: secrets.enc / secrets.key (section 5)
    secret_index.dart                    # NEW: secrets.index, IDs held by the keyring and pending deletes
    secure_files.dart                    # NEW: mode-0600 atomic writes shared by the file store and the index
    serial_runner.dart                   # NEW: runs async jobs one at a time (section 7)
  ui/providers.dart                      # + secretStoreProvider
  main.dart                              # + createSecretStore, override
android/app/src/main/kotlin/dev/hectorzelaya/save_sync/secrets/
  SecretsPlugin.kt                       # FlutterPlugin: channel, background thread, error codes
  SecretVault.kt                         # file format and entry logic; no Flutter types (uses org.json)
  KeystoreAead.kt                        # AeadCipher backed by AndroidKeyStore
android/app/src/test/kotlin/.../secrets/SecretVaultTest.kt     # JVM tests, software AES
android/app/src/androidTest/kotlin/.../secrets/KeystoreAeadTest.kt   # real Keystore
integration_test/secret_store_android_test.dart                # contract on the emulator
test/
  fakes/secret_store_contract.dart       # NEW: shared contract suite
  fakes/fake_secret_service.dart         # NEW: pure-Dart org.freedesktop.secrets on a private bus
  fakes/fake_secrets_channel.dart        # NEW: in-memory Kotlin side of the secrets channel
  fakes/prefixed_secret_store.dart       # NEW: per-test IDs on stores that keep data
  adapters/                              # unit tests for each class above
  adapters/secret_service_real_test.dart # real keyring, CI only (section 10.2)
  adapters/secret_fallback_real_test.dart # no keyring at all, CI job and local
docs/secrets.md
docs/manual-tests/secret-store.md
```

No new layer. `adapters` may import `domain` and `platform` only, so it cannot import `AsyncQueue` from `data`; `serial_runner.dart` is a 10-line copy (see section 7). `OperationLog` is in `domain`, so the stores take it as a constructor argument.

### 1.1 Dependencies

| Package | Why | Notes |
|---|---|---|
| `cryptography` `^2.9.0` | AES-256-GCM and secure random for the file fallback | Pure Dart, no native code, SDK `>=3.3`. Used only in `adapters`. A 12-byte nonce and a 16-byte tag from `AesGcm.with256bits()`. Data here is a few hundred bytes, so the pure-Dart speed does not matter. |
| `dbus` (already there) | Secret Service client | Same package as the document portal client in `folder-access`. |

Android uses `javax.crypto` and `java.security.KeyStore`, which are part of the platform. No new Gradle dependency.

## 2. What the interface already says, and what changes

`SecretStore` stays as `project-foundation` wrote it. Two points need care:

- `backend` is a synchronous getter. On Android it is a constant. On Linux it can change at run time (the keyring appears or goes away), so it reports the result of the latest state check. `initialize()` runs one check before `runApp`, and every operation refreshes it, so the UI reads a current value after each call. A screen that shows the R9.2 notice should read `backend` after the operation that matters (save remote, test connection), not once at start-up.
- The interface has no way to say "this cannot be answered now". A `null` from `readPassword` means "no password stored" and nothing else. Failures use `SecretStoreException` (section 3).

## 3. Exceptions

```dart
// lib/platform/secret_exception.dart
sealed class SecretStoreException implements Exception {
  final String message;   // plain language, names the action, fixed text, no ID/path (SS7.2, SS8.3)
  final Object? cause;    // never shown or logged; never holds a password
  const SecretStoreException(this.message, {this.cause});
}
final class SecretStoreLocked      // keyring locked, password is in it
final class SecretStoreUnavailable // keyring not reachable, password is in it
final class SecretUnreadable       // entry or file cannot be decrypted
final class SecretStoreFailure     // anything else (I/O error, bus error)
```

| Type | Message (example) | UI action |
|---|---|---|
| `SecretStoreLocked` | "The password is in your system keyring, which is locked. Unlock it, or enter the password again." | unlock, or re-enter |
| `SecretStoreUnavailable` | "The password is in your system keyring, which is not running now. Start it, or enter the password again." | start keyring, or re-enter |
| `SecretUnreadable` | "The saved password can't be read any more. Enter it again." | re-enter |
| `SecretStoreFailure` | "Could not save the password. Try again." | retry |

A separate hierarchy from `StorageException` because these are not storage errors and the UI handles them in a different place.

## 4. Decisions

### D1. Android: own Kotlin channel (SS3.3)

| Option | Result |
|---|---|
| `flutter_secure_storage` 11.x | Maintained and popular. But its federated Linux plugin (`flutter_secure_storage_linux`) is a hard dependency, and its `CMakeLists.txt` has `pkg_check_modules(LIBSECRET REQUIRED ...)`. The Linux build would need `libsecret-1-dev`, and the AppImage and Flatpak builds would have to bundle or provide libsecret. It also stores the Linux secret through libsecret with no way to see "locked" or "missing" in a form we can act on (SS4.4). It cannot be used for Android only. |
| `androidx.security:security-crypto` | Deprecated by Google. Rejected. |
| **Own channel: AES-256-GCM key in `AndroidKeyStore`, ciphertext in a file** | About 150 lines of Kotlin on `javax.crypto`. Same approach and same plumbing as `folder-access` (decision D2 there). The key never leaves the Keystore. No third-party code in the path of a password. Cost: we maintain it, and we must test against the real Keystore (section 8). |

### D2. Linux Secret Service: direct D-Bus, not libsecret (SS4.1)

R9.1 says "Secret Service (libsecret)". libsecret is the C client library for the Secret Service API. The requirement's purpose is "use the desktop keyring"; this design uses the same API without the library. **This is an interpretation of R9.1 and needs the owner's confirmation.**

| Option | Result |
|---|---|
| `flutter_secure_storage` (libsecret) | See D1. Build and packaging dependency. Opaque errors. |
| Own FFI to libsecret | Needs `libsecret-1.so.0` at run time on every distribution, in the Flatpak runtime and in the AppImage. Native code in the app. |
| **`dbus` package, Secret Service API** | Pure Dart. No native library, so nothing to bundle in the AppImage. Same keyrings: GNOME Keyring, KeePassXC, KDE Wallet (`ksecretd` implements `org.freedesktop.secrets`). Each state in SS4.4 is a distinct D-Bus result we can test with a fake bus, as `portal_dbus_test.dart` does for the document portal. Cost: we implement about 8 calls of the protocol ourselves. |

### D3. Prompting for unlock: once, with a limit (SS4.5)

A locked keyring is common (autologin without PAM unlock, SteamOS Game Mode). Asking the Secret Service to unlock shows a dialog on desktop and nothing in Game Mode, where the call would wait. Rules: no prompt in `initialize()` (start-up must not wait), the first operation that needs the keyring may prompt once and waits at most 5 seconds (a constructor parameter, so it can change after a Steam Deck trial), then the state stays `locked` without further prompts until the UI calls `retryUnlock()`. The cost is one 5 second wait in Game Mode, the first time a password is needed in a run.

### D4. `plain` session (SS4.7)

The Secret Service can encrypt secrets between app and service (`dh-ietf1024-sha256-aes128-cbc-pkcs7`) or send them as is (`plain`). `plain` crosses the user's session bus only. Another process of the same user can already ask the keyring for the item (the Secret Service does not identify callers), so `dh` adds little protection here and needs a Diffie-Hellman and AES-CBC implementation. libsecret itself falls back to `plain`. If a later review wants `dh`, it fits behind `SecretServiceStore` with no other change.

### D5. Fallback file: random key in a separate file, no passphrase (SS5.2, SS5.6)

| Key source | Result |
|---|---|
| Passphrase typed by the user | Real protection against a copied disk. But it needs input at every start, on a handheld with a controller, and it blocks unattended use. Rejected for now. |
| Derived from `/etc/machine-id` or the user name | World-readable inputs. This is obfuscation that looks like encryption. Rejected. |
| **32 random bytes in `secrets.key`, mode 0600, next to `secrets.enc`** | Honest and simple. Same protection level as an unencrypted SSH key. See 5.4 for what that does and does not cover. |

Unreadable file (wrong or missing key, corrupt, unknown version): a read throws `SecretUnreadable`, also on Linux when the keyring holds a value, because the file may have held a newer one. A write or a delete moves `secrets.enc` to `secrets.enc.unreadable` (replacing an older one), logs `secrets.unreadable`, and starts a new file. The other entries in the old file cannot be read anyway, and the old file stays on disk in case the user restores the key.

## 5. `EncryptedFileSecretStore`

### 5.1 Files

| File | Content | Mode |
|---|---|---|
| `secrets.key` | 32 random bytes | 0600 |
| `secrets.enc` | encrypted map ID to password | 0600 |
| `secrets.enc.<pid>-<n>.tmp` (and the same for the key and the index) | the new file before rename, unique per write | 0600 |
| `secrets.lock` | empty; holds the cross-process lock | 0600 |
| `secrets.enc.unreadable` | an old file that could not be read | 0600 |
| `secrets.index` | IDs held by the keyring (section 6.3) | 0600 |

All in the app data folder from `resolveAppDataDir`. The folder is set to 0700 when this store creates it.

### 5.2 Format

```
offset  size  content
0       4     "SSEC"
4       1     format version = 1
5       12    nonce (random, new on every write)
17      n     ciphertext of UTF-8 JSON {"entries":{"<id>":"<password>", ...}}
17+n    16    GCM tag
```

The first 5 bytes are the associated data, so changing the version byte fails authentication. Reading checks magic and version before decrypting. A higher version than 1 is `SecretUnreadable` (an older app must not rewrite a newer file, the same rule as `schemaVersion` in the config).

### 5.3 Writing a file with the right mode

`dart:io` cannot create a file with a mode. Sequence for `secrets.key` and `secrets.enc.tmp`: create the empty file, run `chmod 600` on it, verify with `FileStat.mode`, then write the content. At no time does a file with content have a wider mode. `chmod` is in coreutils and in every Flatpak runtime; if it fails, the write fails with `SecretStoreFailure` and nothing is written. Then flush, close and `rename` over `secrets.enc`. The key is written the same way and flushed before the first `secrets.enc` is written.

### 5.4 What the fallback protects, and what it does not

Written for `docs/secrets.md`, in words the UI can reuse for the R9.2 notice.

Protects against:
- Other users of the computer (folder 0700, files 0600).
- The password showing up in places people copy: the config file, a log, an export, a bug report that includes `secrets.enc` alone. The config has no password field, and `secrets.enc` is ciphertext that does not even show the remote IDs.
- A copy of `secrets.enc` taken without `secrets.key`, for example by a sync tool or backup rule that skips dot-files or a single file.

Does not protect against:
- Any program running as the same user. It can read both files. This is the same level as an SSH key without a passphrase.
- Root, or anyone who copies the whole app data folder or the whole disk. The key is on the same disk.
- A stolen device with an unencrypted disk. Use disk encryption for that.

The Secret Service is better only in one way: the items are encrypted under the user's login password and are unreadable while the keyring is locked. It does not separate programs of the same user either.

### 5.5 Several app processes

`linux/runner/my_application.cc` creates the application with `G_APPLICATION_NON_UNIQUE`, so a user can start two copies. Each copy reads the files, changes a map in memory and writes it back, so two copies could erase each other's passwords, create two different keys, or delete each other's new file. `SecureFiles.locked` takes an exclusive `fcntl` lock on `secrets.lock` (`RandomAccessFile.lock(FileLock.blockingExclusive)`), and `EncryptedFileSecretStore`, `SecretIndex` and every `LinuxSecretStore` operation run inside it. It is reentrant inside one process (a zone value), because POSIX locks are per process and a nested lock would otherwise deadlock on its own file. The key is created, and re-read before every write, under the lock. A second copy waits, which can take as long as the first copy's unlock prompt (5 s). Temporary files have unique names, and any leftover `*.tmp` is removed under the lock.

Because POSIX locks do not exclude two users in one process, the test starts real child processes (`test/tool/secret_writer.dart`). With the lock removed, that test fails.

## 6. `LinuxSecretStore`

### 6.1 Parts

```
LinuxSecretStore
  ├── SecretServiceStore          (D-Bus, section 7)
  ├── EncryptedFileSecretStore    (section 5)
  ├── SecretIndex                 (secrets.index)
  └── SerialRunner                (one operation at a time, SS2.6)
```

`initialize()`: one state check without a prompt, set `backend`, then run the move (6.4). `retryUnlock()`: allow one more prompt and run a check.

### 6.2 State and `backend`

`SecretServiceState { available, locked, missing }` from `SecretServiceStore.check({allowPrompt})`. `backend = available ? libsecret : encryptedFile`. When `backend` changes, log `secrets.backend_changed` with the field `backend` (SS7.3).

### 6.3 The index

`secrets.index` is JSON `{"v":1,"ids":[...],"pendingDelete":[...]}`. `ids` are the IDs that have been written to the keyring and not deleted since. It exists to tell "no password" from "password in a keyring I cannot reach now" (SS6.5). `pendingDelete` holds IDs deleted while the keyring could not be reached; the next usable check deletes their keyring items first (SS6.8). It holds IDs, not secrets. If it is lost, the failure mode is a `null` read instead of a "keyring locked" error; the user enters the password again.

### 6.4 Transition table (SS6.10). Row IDs W, R, D, M, P, S are not the decisions D1 to D5 in section 4

State is the result of the check done at the start of the operation. "File" means `EncryptedFileSecretStore`, "SS" the Secret Service.

| # | Operation | State | File has ID? | Action | Result |
|---|---|---|---|---|---|
| W1 | write | available | any | SS write, SS read-back equal, index add, file remove ID | ok |
| W2 | write | available | any | SS write or read-back fails: file write | ok (a failure to remove the file entry in W1 throws `SecretStoreFailure`) |
| W3 | write | locked or missing | any | file write | ok |
| R1 | read | any | yes | return the file value | value |
| R2 | read | available | no | SS read | value or null |
| R3 | read | locked | no, ID in index | none | throw `SecretStoreLocked` |
| R4 | read | missing | no, ID in index | none | throw `SecretStoreUnavailable` |
| R5 | read | locked or missing | no, ID not in index | none | null |
| D1 | delete | available | any | file remove, index remove, SS delete | ok |
| D2 | delete | locked or missing | any | file remove, ID into `pendingDelete` | ok. The keyring item goes at the next usable check (SS6.8) |
| P1 | any operation | available | ID in `pendingDelete` | delete the keyring item, clear the entry, before reads and moves | ok. A write for the ID clears the entry instead |
| M1 | move (init, and before any operation) | available | file non-empty | per entry: SS write, read-back, index add, file remove | ok |
| M2 | move | available | an entry fails | entry stays in file, retried next check | ok |
| M3 | move | available | file now empty | delete `secrets.enc` and `secrets.key` | ok |
| S1 | any | changes between checks | | update `backend`, log | |

Why the file wins on read (R1 before R2): a write that reaches the keyring removes the file entry (W1). So an ID in both places can only mean the file write is the newer one (it was made while the keyring was unreachable). The move (M1) then copies it over the older keyring item.

Why no copy from the keyring to the file: it would silently turn a keyring password into a weaker file password, and it cannot work when the keyring is unreachable, which is the only time it would be wanted.

Edge cases the table implies, each with a test:
- Password changed in Game Mode (W3), keyring returns: M1 replaces the older keyring item.
- Keyring item exists, index lost, keyring `available`: R2 still finds it.
- Deleted while the keyring was away, keyring returns: P1 removes the item before a read can see it.
- Keyring removed after use: R4 for IDs in the index, null for the rest; W3 for new writes. The user re-enters passwords and they go to the file.
- Two app instances: the Linux runner uses `G_APPLICATION_NON_UNIQUE`, so they happen. Section 5.5 covers it.

## 7. `SecretServiceStore` (D-Bus)

Names: service `org.freedesktop.secrets`, root path `/org/freedesktop/secrets`, interfaces `org.freedesktop.Secret.Service`, `.Collection`, `.Item`, `.Session`, `.Prompt`.

Per operation:

1. `OpenSession("plain", Variant(""))` returns the session path. Any D-Bus error here that means "no service" (no bus, service unknown after activation, timeout 3 s) gives `missing`.
2. `ReadAlias("default")`. Path `/` gives `missing` (SS4.3: no collection is created).
3. Read `Locked` on the collection. True gives `locked` unless unlock succeeds:
   `Unlock([collection])` returns `(unlocked, prompt)`. A prompt path other than `/` is run only when `allowPrompt` is set and no prompt has been used in this run (D3): subscribe to `Prompt.Completed`, call `Prompt.Prompt("")`, wait up to 5 s, call `Prompt.Dismiss` on timeout. Then read `Locked` again.
4. The operation:
   - write: `Collection.CreateItem({Label, Attributes}, Secret(session, [], utf8(password), "text/plain"), replace: true)`
   - read: `Collection.SearchItems(attrs)`, then `Item.GetSecret(session)` on the first unlocked match
   - delete: `Collection.SearchItems(attrs)`, then `Item.Delete()` on each match
5. `Session.Close()`, also on errors.

`CreateItem` with `replace: true` replaces an item with the same attributes, which is how a rewrite works. A returned prompt path from `CreateItem` or `Delete` (a keyring that locks again between steps) counts as `locked` for this call.

State result is cached for 2 seconds (SS4.6) so that a read followed by a write does not do the whole sequence twice. The cache is dropped on any error.

D-Bus failures that are not "no service" (a malformed reply, access denied) become `SecretStoreFailure`, and the Linux store then treats the keyring as not usable for this operation: writes go to the file (W2), reads return from the file or throw per R3/R4 with `missing`.

Flatpak: needs `--talk-name=org.freedesktop.secrets`. Without it the service looks `missing` and the file fallback is used, with the notice. `packaging` must grant it (`docs/secrets.md`). AppImage: nothing to bundle (D2).

`SerialRunner` is a copy of `AsyncQueue` in `lib/data`. A shared one would need to move to `domain`, which is a refactor outside this spec. The duplicate is 10 lines and has its own test.

## 8. Android

```
Dart AndroidSecretStore --MethodChannel "dev.hectorzelaya.save_sync/secrets"--> SecretsPlugin
                                                                                   └── SecretVault ── AeadCipher ── KeystoreAead (AndroidKeyStore)
```

Calls: `read(id)`, `write(id, password)`, `delete(id)`. The plugin runs them on one background executor (serial). Error codes: `unreadable`, `failure`. Dart maps them to `SecretUnreadable` and `SecretStoreFailure` with the fixed messages from section 3. A `PlatformException`'s own message is never copied (SS7.2).

`KeystoreAead`: key alias `save_sync_secrets_v1`, `KeyGenParameterSpec` with `PURPOSE_ENCRYPT | PURPOSE_DECRYPT`, `BLOCK_MODE_GCM`, `ENCRYPTION_PADDING_NONE`, key size 256, `setUserAuthenticationRequired(false)` (no lock-screen gate, because a sync may run unattended). It asks for StrongBox when the device has it and uses the normal Keystore on `StrongBoxUnavailableException`. The IV comes from the Keystore on encrypt (`setRandomizedEncryptionRequired(true)`).

`SecretVault` (plain Kotlin and `org.json`, no Flutter types) file `noBackupFilesDir/secrets.json` (the name differs from the Linux file because the format does): `{"v":1,"entries":{"<id>":"<base64(iv || ciphertext || tag)>"}}`. Associated data is the UTF-8 ID (SS3.2). Written with `AtomicFile`. A new key is created when none exists. The error cases: key missing or `KeyPermanentlyInvalidatedException`, a failed tag, or a bad base64 value give `unreadable` for that ID only; other IDs stay readable. `write` for such an ID replaces the entry; if the key is missing it creates one (older entries then stay unreadable, and they are listed as `unreadable` on read).

`minSdk` is 29 in this project, so AES-GCM in the Keystore (API 23) is always there.

Testing note: Robolectric has no `AndroidKeyStore` provider, so `SecretVault` takes an `AeadCipher` and the JVM tests give it a software AES key. The Keystore is tested only on the emulator, which is slower but is the only way to test it.

## 9. Wiring

```dart
// ui/providers.dart
final Provider<SecretStore> secretStoreProvider = Provider<SecretStore>(
  (Ref ref) => throw UnimplementedError('secretStoreProvider'),
);

// adapters/secret_services.dart
Future<SecretStore> createSecretStore(Directory dir, OperationLog log) async {
  if (Platform.isAndroid) return AndroidSecretStore();
  final LinuxSecretStore s = LinuxSecretStore(dir, log: log);
  await s.initialize();
  return s;
}
```

`main.dart` awaits it before `runApp` and overrides the provider. `initialize()` has a hard upper bound (the 3 s state check, no prompt), so a missing keyring cannot hold the start-up for long. Widget tests override the provider with `FakeSecretStore`.

## 10. Tests

### 10.1 Contract suite

`secretStoreContract(String name, Future<SecretStore> Function() create, {Future<SecretStore> Function()? reopen})` in `test/fakes/secret_store_contract.dart`. It covers SS2: missing read is null; write then read; overwrite; delete then read; delete of an unknown ID; independent IDs; empty, Unicode (including a character outside the BMP), 4,096-unit and newline passwords; odd IDs; ten concurrent writes to different IDs and to the same ID; reopen reads the same values.

| Run against | Where |
|---|---|
| `FakeSecretStore` | `flutter test` |
| `EncryptedFileSecretStore` on a temp folder | `flutter test` |
| `SecretServiceStore` and `LinuxSecretStore` on the pure-Dart fake bus | `flutter test` |
| `SecretServiceStore` and `LinuxSecretStore` on a real `gnome-keyring` | CI job `secrets-linux-keyring` |
| `LinuxSecretStore` with no session bus | CI job `secrets-linux-nokeyring`; checks `backend == encryptedFile` and both file modes |
| `AndroidSecretStore` on the real Keystore | `android-instrumented.yml` |
| `AndroidSecretStore` over an in-memory channel | `flutter test` (protocol and error mapping only) |

### 10.2 Real keyring job

The real keyring tests are in one file with a tag. The test reads `REQUIRE_SECRET_SERVICE`: when it is `1` and no keyring answers, the tests fail; when unset (a developer machine, the plain `check` job), they skip. The CI job:

```
sudo apt-get install -y gnome-keyring dbus-x11
dbus-run-session -- bash -c '
  echo "" | gnome-keyring-daemon --unlock --components=secrets >/dev/null
  REQUIRE_SECRET_SERVICE=1 flutter test test/adapters/secret_service_real_test.dart'
```

Starting `gnome-keyring-daemon --unlock` with an empty password creates and unlocks the `login` collection and its `default` alias. This recipe is common but has not been run for this repository; the first CI run confirms it (listed in section 11). The no-keyring job runs `dbus-run-session` without starting the keyring, and a second run with `DBUS_SESSION_BUS_ADDRESS` unset.

### 10.3 Fake Secret Service

`fake_secret_service.dart` is a `DBusObject` tree on a private `DBusServer` (as in `portal_dbus_test.dart`) with switches: absent, no default collection, locked and unlock succeeds, locked and prompt dismissed, locked and prompt never completes, replies slowly, fails with a given error. It keeps items as a map, and exposes `rawItems` so the leak test can search them (SS9.4).

### 10.4 Leak test (SS7, SS9.4)

One sentinel (`pw-SENTINEL-7f3a`) written through every store, with every failure switch on. The test collects: the log file from `FileOperationLog`, `toString()` and `message` and `cause.toString()` of every thrown exception, raw bytes of `secrets.enc`, `secrets.key`, `secrets.index`, the temporary file, and the fake bus items' attributes and label. The sentinel must be in none of them, except the Secret Service item's secret value in the fake (which is where it belongs) and the decrypted result returned to the caller.

## 11. Open questions and risks

1. **R9.1 wording.** Decided: D2 uses the Secret Service API without libsecret, and `docs/requirements.md` R9.1 now says "the D-Bus API that libsecret also uses".
2. **Game Mode wait.** Decided: 5 seconds, one time per run (D3). Tune after trying it on a Steam Deck. No Game Mode detection.
3. **`plain` session.** Decided: keep (D4).
4. **Known limits that review raised and this design accepts.**
   - A pending delete records the ID, not the collection. If a different collection becomes the default while the original is away, the original's item is not cleaned. Default collections rarely change; tracking the collection path would add a format change for it.
   - A damaged `secrets.index` (only possible by outside editing, because writes are atomic) reads as empty, so pending deletes in it are lost. A file that exists but cannot be read is an error, not an empty index.
   - The transient-versus-lost key check in `KeystoreAead` uses `KeyStoreException.isTransientFailure` (API 33 and later). It is untested on a device; older devices treat an unrecoverable key as lost.
5. **CI recipe for `gnome-keyring`** (10.2) is untested in this repository. The authoring sandbox has no D-Bus daemon or keyring and could not install them, so the real-keyring test file (`secret_service_real_test.dart`) has not run against a real service, only the pure-Dart fake. If the job proves flaky, make that one job non-blocking.
6. **KDE Wallet.** `ksecretd` implements the Secret Service API since KDE Frameworks 6.x, but a default collection may be missing on some setups. That shows up as `missing` (SS4.3) and the file fallback is used. The manual test covers it.
7. **Android Keystore on odd devices.** Some devices have buggy Keystores. Errors map to `failure` or `unreadable`, and the user can re-enter the password. There is no software fallback on Android by design (R9.1).
8. **Not included:** a passphrase for the file fallback (D5), `dh` sessions (D4), automatic cleanup of keyring orphans (SS6.8).
