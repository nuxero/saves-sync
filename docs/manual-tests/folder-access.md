# Manual tests: folder access

These checks need hardware or a desktop session that the automated tests do not have. Run them before a release that changes `lib/adapters/`, `android/app/src/main/kotlin/**/saf/` or the folder pickers. Write down the device, Android or distribution version, and the result of each step.

The folder picker and the folder screens are placeholders until `controller-ui`. Until then, run these steps with the debug build and the temporary test screen described in "Test harness" below.

## Test harness

Until `controller-ui` exists there is no screen for folders. Use a throw-away `main` (not committed) that calls the services from `createFolderServices()`:

```dart
final FolderServices s = createFolderServices();
final FolderRef? ref = await s.picker.pickFolder();
final result = await testRemoteStorage(StorageFolderRemote(s.access, ref!));
// print result.steps and result.leftovers
```

Print the `FolderRef.locator` too, so you can restart the app and use it again without picking: save it in a text file on the device.

## A. Android with a real USB drive over OTG

Needs: an Android 10 or newer device with USB OTG, an OTG adapter or a phone-compatible USB drive, and drives formatted exFAT, FAT32 and (if the device mounts it) ext4 or NTFS. Do each step with each file system.

1. Plug the drive in. Wait until the Files app shows it.
2. Call `pickFolder()`. In the system picker choose the USB drive.
   - **Android 11 and newer:** try to use the root of the drive. Note whether "Use this folder" is enabled or greyed out. If it is greyed out, create a folder (for example `SaveSync`) with the picker's menu and choose that. Record what the device did. This decides how `controller-ui` must word the picker help text.
3. After choosing, confirm the "Allow access" dialog. Expected: `pickFolder()` returns a URI that starts with `content://com.android.externalstorage.documents/tree/` followed by the volume ID of the drive (for example `1A2B-3C4D%3A...`), not `primary`.
4. Run "Test connection". Expected: all eight steps pass and the drive holds no `.save-sync-test-*` folder afterwards (check with the Files app).
5. Write a test tree with `StorageFolderRemote`: a folder `.partial-test`, 20 files of 1 MiB inside two sub folders, then rename it to `test`. Expected: the rename works and the files are intact (compare checksums on a computer).
6. Write one file of 2 GiB or more (use a drive with enough space). Watch the app memory in `adb shell dumpsys meminfo dev.hectorzelaya.save_sync` during the copy. Expected: the total PSS stays within about 150 MB above its idle value, and the checksum matches.
7. Check free space: `freeSpace()` returns a number close to the free space that the Files app shows for the drive. Record any difference. For a drive the provider does not report, `null` is acceptable.
8. **Persisted permission across a restart.** Force-stop the app (Settings, Apps, Save Sync, Force stop), start it, and run "Test connection" with the saved locator, without picking again. Expected: it passes.
9. **Persisted permission across a reboot.** Restart the device, plug the drive in, run "Test connection" with the saved locator. Expected: it passes.
10. **Unplug while idle.** Pull the drive out. Run `stat` on the root. Expected: `StorageAccessLost` with reason `unavailable`, and the message "The folder or drive is not available. Connect the drive, or pick the folder again."
11. **Plug it back in.** Expected: the same locator works again without picking. If it does not on this device, write that down: it means the UI must always offer "pick again" and not only "connect the drive".
12. **Unplug during a write.** Start copying the 2 GiB file and pull the drive. Expected: the write fails with `StorageAccessLost` (or `StorageOtherError`) within a few seconds and the app does not crash or hang. After plugging the drive in, the partial file exists; deleting it works.
13. **Revoke the permission.** Android has no screen that lists folder grants, so call `release(ref)` and then `stat`. Expected right after the release, in the same process: either `StorageAccessLost` with reason `permission`, or still working, because Android keeps the temporary grant of the picking session until the app process ends. After a force-stop and a restart, `stat` must fail with reason `permission`.
14. **Two drives.** Plug in two drives and pick a folder on each. Call `compare` on the two locators. Expected: `disjoint`. Pick a folder, then a sub folder of it on the same drive: `compare` returns `aInsideB` or `bInsideA`.
15. **Name tests on the drive.** Create folders and files named `Save Game 1`, `ハデス`, `a.b.c`, `.hidden`, and one name with 120 characters. Expected: they list and read back with the same names. Try `Saves` and `saves` in one folder: expected `StorageAlreadyExists` on exFAT and FAT32 (the volume ignores case).
16. **Limit check.** Pick the same folder 5 times in a row and release each time. No error appears. (The grant limit is 128 before Android 11 and 512 from Android 11.)

## B. Android on the emulator or device (picker without a USB drive)

Run the automated tests first (`android/app/src/androidTest`, see the README). Then:

1. Pick `Documents` and `Download` on the internal storage. Expected: `Download` is refused by the system on Android 11 and newer; the app shows the system's message and returns no folder.
2. Pick a folder under `Documents`, then the `home` root if the picker offers it. Call `compare` on both. Expected: `aInsideB` or `same` as the folders suggest (the `home` volume is `primary:Documents`).
3. Pick a folder, delete the folder in the Files app, then call `list`. Expected: `StorageAccessLost` (reason `unavailable`).

## C. Linux, AppImage

1. Start the AppImage on a desktop session (not Flatpak). Call `pickFolder()`. Expected: the GTK folder chooser opens. Pick `~/SaveSyncTest`. The locator is `/home/<user>/SaveSyncTest`.
2. Run "Test connection". Expected: passes.
3. Type a path: `fromTypedPath('~/SaveSyncTest')` returns the same folder; `fromTypedPath('/nope')` throws `StorageNotFound` with "No folder at that path."
4. Restart the AppImage. Use the saved locator. Expected: works.
5. Rename the folder in a file manager and call `stat`. Expected: `StorageAccessLost` (`unavailable`).
6. `compare` of `~/SaveSyncTest` and a symbolic link to it: `same`. Of `~/SaveSyncTest/a` and `~/SaveSyncTest`: `aInsideB`. Of `~/Saves` and `~/saves` on an ext4 home: `unknown` (expected; case rule).
7. Put the folder on a USB drive or SD card (`/run/media/<user>/<label>/...`), repeat steps 1, 2, 4. Unmount the drive and call `stat`: `StorageAccessLost` (`unavailable`). Mount again at the same path: works.
8. Free space: `freeSpace()` returns a number that matches `df -h` for that folder.

## D. Linux, Flatpak

Needs the Flatpak build from `packaging`, or a local build with the finish args from "Requirements on packaging" in `design.md` section 3.3. The app must have no `--filesystem` permission for the home folder: check with `flatpak info --show-permissions <app id>`.

1. Call `pickFolder()`. Expected: the desktop portal dialog opens (it looks like the desktop's own chooser, not GTK's plain dialog).
2. Pick `~/SaveSyncTest`. Expected: the locator starts with `/run/user/<uid>/doc/` and ends with `/SaveSyncTest`. Note the full value.
3. Run "Test connection" on it. Expected: passes, and the host folder `~/SaveSyncTest` holds no leftovers.
4. Restart the app (`flatpak kill <app id>` then start it). Use the saved locator. Expected: works with no new dialog.
5. Reboot the machine and repeat step 4. Expected: works. (The document portal keeps the grant in its permission store.)
6. **Typed path.** Type `/home/<user>/SaveSyncTest`. Expected: `StorageNotFound` with the hint "Use Choose folder", because the sandbox cannot see it.
7. **Revoke.** Run `flatpak permission-reset <app id>` and then call `stat` on the saved locator. Expected: `StorageAccessLost`. Pick the folder again: works.
8. **Compare.** Pick `~/SaveSyncTest` and then `~/SaveSyncTest/Sub` (create it first). `compare` must return `aInsideB`/`bInsideA`. This needs the portal lookup. Record the result; if it is `unknown`, run `gdbus call --session --dest org.freedesktop.portal.Documents --object-path /org/freedesktop/portal/documents --method org.freedesktop.portal.Documents.Info <doc id>` on the host and compare its answer with what the app expects (a NUL-terminated byte array of the host path and a map of apps).
9. **Same folder picked twice.** Pick the same folder twice. Both locators may differ in the document ID. `compare` must still return `same`.
10. **Free space on a portal path.** Call `freeSpace()`. Record whether it returns a number that matches the host drive or `null`.
11. **SD card on a Steam Deck.** Pick a folder on the SD card (`/run/media/mmcblk0p1/...`) through the portal. Run steps 3 and 4. Unmount the card in Desktop Mode and call `stat`: `StorageAccessLost`.

## E. Steam Deck Game Mode

1. Add the app to Steam as a non-Steam game (see the `packaging` spec) and start it in Game Mode.
2. Call `pickFolder()`. Record whether the chooser dialog is visible and can be used with the controller. If it is not visible (a known problem of some portal dialogs under gamescope), note it: the UI must then offer a typed path or a Desktop Mode setup step.
3. With a locator picked in Desktop Mode, run "Test connection" in Game Mode. Expected: passes.

## Recording results

Add a line per run to the pull request: date, device, OS version, file system, steps that failed or surprised you. Open an issue for each deviation from "Expected".
