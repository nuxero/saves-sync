# Passwords

Save Sync keeps WebDAV passwords in the safest place the device has. Passwords are keyed by remote ID, never stored in `config.json` and never written to the log (R9.3). The code is in `lib/adapters/` (spec `secret-store`, `.kiro/specs/secret-store/`).

## Backends

| Platform | Backend (`SecretBackend`) | Where the password lives |
|---|---|---|
| Android | `keystore` | AES-256-GCM key inside the Android Keystore (not exportable). The encrypted values are in `secrets.json` in the app's no-backup folder, so Auto Backup never copies ciphertext without its key. |
| Linux, keyring usable | `libsecret` | An item in the default collection of the Secret Service (GNOME Keyring, KeePassXC, KDE Wallet), with the attributes `xdg:schema = dev.hectorzelaya.save_sync.RemotePassword` and `remote-id`. The label is `Save Sync remote password`. |
| Linux, no usable keyring | `encryptedFile` | `secrets.enc` in the app data folder, encrypted with the key in `secrets.key`. The UI must tell the user when this is in use (R9.2). |

The Linux code speaks the Secret Service API on the D-Bus session bus itself. It does not link libsecret, so there is nothing to install on the user's machine and nothing to bundle in an AppImage. Secrets travel in the `plain` session over the user's own session bus.

## How the Linux store picks a backend

Before each operation the store checks the Secret Service:

| State | Meaning |
|---|---|
| `available` | A default collection exists and is unlocked. |
| `locked` | The collection is locked and the user did not unlock it. |
| `missing` | No session bus, no service, no default collection, or no answer within 3 seconds. |

A locked keyring is common (autologin, SteamOS Game Mode). Neither the start-up check nor the start-up move or pending deletes ever prompt. The store asks the keyring to unlock **once per app run**, on the first operation that needs it, and waits at most 5 seconds for the user. In Game Mode no dialog appears, so that first operation takes 5 seconds longer. The app start never prompts. After a refusal or a timeout the state stays `locked` without further prompts; the UI can call `LinuxSecretStore.retryUnlock()`.

`SecretStore.backend` says where the **next write** goes. It changes when the keyring appears or goes away, so read it after the operation that matters.

## Several app processes

The Linux runner lets a user start more than one copy of the app. All changes to the secret files and to `secrets.index` happen under an exclusive lock on `secrets.lock`, so two copies cannot erase each other's passwords. A second copy waits for the first, which can take up to the 5 second unlock wait.

## Moving between backends

- **Write:** to the keyring when `available`. The store reads it back to check, then removes that ID from the file. If the keyring write fails, the password goes to the file and the call succeeds. When the keyring is `locked` or `missing`, the write goes to the file.
- **Read:** the file first, then the keyring. A password in the file is always the newer one, because a write that reaches the keyring removes the file entry.
- **File to keyring:** when the keyring is `available`, entries in the file move into it, one at a time, each checked by reading it back. Entries that fail stay in the file and are retried at the next check. When the file is empty, `secrets.enc` and `secrets.key` are deleted.
- **Keyring to file:** never. A password in a keyring that cannot be reached cannot be copied, and copying one that can be reached would silently weaken its protection. `secrets.index` records which IDs are in the keyring, so a read can say "the password is in the keyring, which is locked" (`SecretStoreLocked`) or "not running" (`SecretStoreUnavailable`) instead of returning "no password". The user enters the password again, and it goes to the file.
- **Delete:** removes the ID from the file and the keyring. If the keyring cannot be reached, the ID is listed in `secrets.index` as a pending delete, and the keyring item is removed at the next check that reaches the keyring. Until then `readPassword` returns null for it.

## The encrypted file fallback

`secrets.key` is 32 random bytes from the operating system. `secrets.enc` is `"SSEC"`, a version byte, a random 12-byte nonce, the AES-256-GCM ciphertext of a JSON map from ID to password, and the 16-byte tag. The IDs are inside the encrypted part. Both files and the temporary file are created with mode 0600 before any content is written, and replaced by rename.

**It protects against:**
- Other users of the computer (folder 0700, files 0600).
- The password appearing where people copy things: the config file, a log, an export, or a bug report that includes `secrets.enc` alone.
- A copy of `secrets.enc` taken without `secrets.key`, for example by a backup or sync rule that picks one file.

**It does not protect against:**
- Any program running as the same user: it can read both files. This is the same level as an SSH key without a passphrase.
- Root, or anyone who copies the whole app data folder or the disk. The key is on the same disk.
- A stolen device with an unencrypted disk. Use disk encryption for that.

The Secret Service is better in one way: its items are encrypted under the login password and cannot be read while the keyring is locked. It does not separate programs of the same user either.

There is no passphrase option. It would need typing at every start on a handheld, and it would block unattended use. If `secrets.enc` cannot be read (missing or wrong key, damaged, newer format), reads throw `SecretUnreadable`, even for a password the keyring holds, because the unreadable file may have held a newer one. The next write or delete moves the old file to `secrets.enc.unreadable` and starts a new one, so the user only has to enter the passwords again, and a restored key cannot bring a stale entry back.

## Files the config export must skip

All of these are in the app data folder and must never be copied into an export or a bug report: `secrets.enc`, `secrets.key`, `secrets.index`, `secrets.lock`, `secrets.enc.unreadable`, and any `secrets.*.tmp` (temporary files of a write that was interrupted). On Android the data is in `secrets.json` in the no-backup folder, which is outside the app data folder.

## Packaging

- **Flatpak:** the build must grant `--talk-name=org.freedesktop.secrets`. Without it the keyring looks `missing` and the file fallback is used, with the notice.
- **AppImage:** nothing to bundle. The Secret Service is reached over D-Bus.
- **Steam Deck Game Mode:** usually no unlocked keyring. Expect the file fallback, and the 5 second wait described above if a locked keyring exists.

## Errors

`SecretStoreException` (in `lib/platform/secret_exception.dart`) has fixed, plain-language messages that name an action. They never contain a password, a remote ID, a path or a D-Bus object path.

| Exception | When | What the user does |
|---|---|---|
| `SecretStoreLocked` | The password is in the keyring and it is locked | Unlock it, or enter the password again |
| `SecretStoreUnavailable` | The password is in the keyring and it is not running | Start it, or enter the password again |
| `SecretUnreadable` | An entry or the file cannot be decrypted | Enter the password again |
| `SecretStoreFailure` | Anything else | Try again |
