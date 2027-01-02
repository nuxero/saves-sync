# Pushing a game

What Save Sync does when you push, and what it leaves on the remote if it stops half way. The code is in `lib/engine/push.dart` (spec `push`, `.kiro/specs/push/`).

## What a push does

1. Checks that this game is not busy, that the device has a name, and that the target folder and a storage folder remote do not overlap. Nothing is read or written before that check passes.
2. Reads the target folder once to count files and bytes. The target folder is never written: the push code can only read it.
3. Lists the game's folder on the remote. If the newest snapshot there is newer than now (a device clock may be wrong), or the target folder holds no file, the push stops and asks you to confirm. Nothing has been written yet.
4. Writes a note in the app's journal, creates `.partial-<snapshot name>` and copies every file into it, at most 3 at a time. The name is `YYYY-MM-DD_HH-MM-SS_<device name>` in UTC.
5. Lists every folder of the partial and compares names, types and sizes with what it read in step 2.
6. Renames `.partial-<name>` to `<name>`. The snapshot exists only from this moment.
7. Saves the time of the push in the game (`lastPush`) and removes the journal note.

If a file changes while it is copied, the push fails and tells you to close the game or the tool that writes it. A snapshot with the same name is never overwritten.

Links: a symbolic link to a file is pushed as a file. A symbolic link to a folder is not pushed and not followed. If a game keeps its saves behind a folder link, pick the real folder as the target.

## Cancel and failure

When a push fails or you cancel it, the app deletes the partial snapshot and says whether it worked. If the delete fails (the network is down), the partial stays and the journal note stays, so the next start of the app tries again. Cancel is too late once the final rename has been sent: the push then finishes.

## If the app is killed

"Killed" means the process ends or the device sleeps and the push never continues. The remote then holds at most one partial snapshot from this push, and never a snapshot that is incomplete. Partials are ignored by the snapshot list and by pull.

| The app stops during | The remote holds | At the next start |
|---|---|---|
| the checks, the scan, the listing | nothing new | nothing to do |
| writing the journal note | nothing new | the note is dropped |
| creating the game's folder (first push) | an empty game folder | the empty folder stays, it is harmless |
| creating the partial folder | an empty `.partial-<name>` or nothing | the partial is deleted |
| copying the files | `.partial-<name>` with some of the files | the partial is deleted |
| the check of the partial | a complete `.partial-<name>` | the partial is deleted |
| the rename | `.partial-<name>` (not renamed) or `<name>` (renamed) | the partial is deleted, or the snapshot is recorded as the last push |
| after the rename | `<name>`, complete | recorded as the last push if it was not |
| the cleanup after a failure or cancel | a partial that is being deleted | the partial is deleted |

The app never finishes a rename for a killed push: a complete partial is deleted and you push again. The only case it does not fix is a server that moves a folder by copying it (neither the servers in `docs/webdav.md` nor a storage folder do): if both `.partial-<name>` and `<name>` exist after a kill during the rename, the app changes nothing and writes an error in the log.

If the remote cannot be reached at the next start, the note stays and the app tries again at the start after. Partials that the journal does not know (older than this feature, or from another device) are cleaned up by the "old partial snapshots" list of the maintenance screen (spec `remote-retention`).

## Files

| File | What |
|---|---|
| `operations.journal` in the app data folder | the running pushes: game, remote, snapshot name, phase. No password, URL, label or file name. |
| `operations.log` | one entry at the start and one at the end of a push, and one per repeat after a network error. No file names. |
