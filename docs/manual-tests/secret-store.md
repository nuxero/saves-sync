# Manual tests: secret store

These checks need a desktop session, a keyring, a handheld or a device that CI does not have. Run them before a release that changes `lib/adapters/*secret*`, `lib/adapters/secure_files.dart` or `android/**/secrets/`. Write down the device, the distribution or Android version, and the result of each step.

Until `controller-ui` exists there is no screen for passwords. Use a throw-away `main` (not committed) that calls the store from `createSecretStore`:

```dart
final Directory dir = await resolveAppDataDir();
final SecretStore s = await createSecretStore(dir, InMemoryOperationLog());
print(s.backend);
await s.writePassword('manual-1', 'pw-one');
print(await s.readPassword('manual-1'));
print(s.backend);
```

For steps that restart the app, use a read-only version first, so that a lost entry cannot be hidden by a new write:

```dart
final SecretStore s = await createSecretStore(dir, InMemoryOperationLog());
print(s.backend);
print(await s.readPassword('manual-1')); // expect pw-one
```

Files to look at (Linux): `~/.local/share/dev.hectorzelaya.save_sync/` (or the Flatpak data folder): `secrets.enc`, `secrets.key`, `secrets.index`.

## A. GNOME Keyring (Linux desktop)

1. Log in normally, run the snippet. Expect `libsecret`, the password read back, and no `secrets.enc`.
2. Open Seahorse ("Passwords and Keys"). Expect an item `Save Sync remote password`. Check the attributes show `remote-id` and the schema, and nothing else.
3. `deletePassword('manual-1')`. Expect the item to disappear.

## B. KDE Wallet (Plasma, SteamOS desktop mode)

1. Make sure KDE Wallet is enabled and its Secret Service bridge is running (`ksecretd`; on Plasma 5 `kwalletd5` with the freedesktop.org Secret Service integration).
2. Run the snippet. Note the backend you get: `libsecret` means the bridge has a default collection. `encryptedFile` means it has none; that is expected on some setups (design 11, item 5). Record which.
3. If it was `libsecret`, repeat A.2 with KDE's wallet manager.

## C. Keyring stopped (file fallback and the move back)

1. Stop the keyring, or start the app from a shell with `DBUS_SESSION_BUS_ADDRESS=` empty. Run the snippet. Expect `encryptedFile`.
2. `ls -l` the data folder. Expect `secrets.enc` and `secrets.key` with mode `-rw-------`.
3. `grep -c pw-one secrets.enc` prints 0.
4. Start the keyring again (log in normally), run the read-only snippet. Expect the password to read back, `backend` to be `libsecret`, and `secrets.enc` and `secrets.key` to be gone (moved into the keyring).
5. Stop the keyring and read `manual-1`. Expect `SecretStoreUnavailable`, not a null.

## D. Locked keyring

1. Lock the keyring (Seahorse: right-click the Login keyring, Lock).
2. Run the snippet. Expect a start without a prompt, then one unlock dialog on the first write or read. Cancel it. Expect the write to go to the file, `backend` to be `encryptedFile`, and no second dialog on the next call.
3. Unlock the keyring in Seahorse. Run any call. Expect the file entry to move to the keyring.

## E. SteamOS Game Mode (Steam Deck)

1. Boot to Game Mode with a keyring that is locked at login. Start the app as a non-Steam shortcut with the throw-away `main`.
2. Expect the first password call to take about 5 seconds longer, with no dialog, and then to use the file.
3. Record the delay. If it feels too long, change `promptTimeout` (design 11, item 2).
4. Switch to desktop mode, unlock the keyring, run the app. Expect the passwords to move.

## F. Flatpak

1. Build the Flatpak without `--talk-name=org.freedesktop.secrets`. Expect `encryptedFile` and the notice (once the UI exists).
2. Add the permission (`flatpak override --user --talk-name=org.freedesktop.secrets <app id>`). Expect `libsecret` and the move of existing file entries.

## G. Android device

1. Install the debug build. Run the snippet. Expect `keystore` and the password read back.
2. Force-stop and restart the app. Run the **read-only** snippet first. Expect `pw-one`.
3. `adb shell run-as dev.hectorzelaya.save_sync cat no_backup/secrets.json`. Expect base64 values and no password.
4. Back up and restore through `adb backup` or the Google backup test tool (`bmgr`). Expect `secrets.json` not to be in the backup.
5. Change the screen lock, then read. Expect the password to still read (the key does not need the lock screen).
6. Clear the lock screen on a device that was set up with a hardware key (if you have one). Record what happens.
