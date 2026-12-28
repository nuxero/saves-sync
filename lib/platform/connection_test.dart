/// "Test connection" for any [RemoteStorage] (R2.5).
///
/// Written for storage folder remotes (spec `folder-access`) and reused by
/// `webdav-remote`. It works only through the interface, so the same steps run
/// against a folder or a server.
library;

import 'dart:math';

import 'remote_storage.dart';
import 'storage_common.dart';
import 'storage_exception.dart';

enum ConnectionStep {
  list,
  createFolder,

  /// The new folder, whose name starts with a dot, shows in a listing. nginx
  /// with `dav-ext` leaves such names out (spec `webdav-compat`, F3), which
  /// would hide partial snapshots and save files that start with a dot.
  listShowsNew,
  writeFile,
  checkSize,
  renameFile,
  renameFolder,
  deleteFile,
  deleteFolder,
}

final class StepResult {
  final ConnectionStep step;

  /// Null when the step worked.
  final StorageException? error;
  const StepResult(this.step, [this.error]);

  bool get ok => error == null;
}

final class ConnectionTestResult {
  /// The steps that ran, in order. Steps after the first failure do not run.
  final List<StepResult> steps;

  /// Names left in the remote because cleanup failed. The user can delete them.
  final List<String> leftovers;

  const ConnectionTestResult(this.steps, this.leftovers);

  bool get ok =>
      steps.length == ConnectionStep.values.length && steps.every((s) => s.ok);

  StepResult? get firstFailure {
    for (final StepResult s in steps) {
      if (!s.ok) return s;
    }
    return null;
  }

  StorageException? get firstError => firstFailure?.error;

  /// The remote cannot be reached and the user must pick the folder again
  /// (R3.7).
  bool get accessLost => firstError is StorageAccessLost;
}

/// Prefix of every name the test creates. It never parses as a snapshot name
/// (R5.3).
const String connectionTestPrefix = '.save-sync-test-';

/// The message of the [ConnectionStep.listShowsNew] failure.
const String hiddenNamesMessage =
    'The server leaves names that start with a dot out of folder listings. '
    'Save Sync needs them for snapshots in progress and for save files that '
    'start with a dot. Use a server that lists them.';

const List<int> _probe = <int>[
  83, 97, 118, 101, 83, 121, 110, 99, 32, 116, 101, 115, 116, 10, //
];

/// Runs the checks in the base path of [remote] and cleans up after itself.
///
/// Steps: list, create a folder, list again and find it (its name starts
/// with a dot), write a small file, check its size, rename
/// the file, rename the folder (the `.partial-` step of a push, R4.3), delete
/// the file, delete the folder. After the first failure the other steps are
/// skipped and cleanup runs. Nothing but the names it created is touched.
Future<ConnectionTestResult> testRemoteStorage(
  RemoteStorage remote, {
  Random? random,
  CancelToken? cancel,
}) async {
  final Random rng = random ?? Random.secure();
  final String suffix = List<String>.generate(
    8,
    (_) => rng.nextInt(16).toRadixString(16),
  ).join();
  final String folderName = '$connectionTestPrefix$suffix';
  final RelPath folder = RelPath.root.child(folderName);
  final RelPath renamedFolder = RelPath.root.child('$folderName-r');
  RelPath currentFolder = folder;
  RelPath file = folder.child('probe.tmp');

  final List<StepResult> steps = <StepResult>[];
  bool created = false;

  Future<bool> run(ConnectionStep step, Future<void> Function() body) async {
    try {
      await body();
      steps.add(StepResult(step));
      return true;
    } on StorageException catch (e) {
      steps.add(StepResult(step, e));
      return false;
    } catch (e) {
      steps.add(
        StepResult(
          step,
          StorageOtherError('The storage gave an unexpected answer.', cause: e),
        ),
      );
      return false;
    }
  }

  Future<void> body() async {
    if (!await run(
      ConnectionStep.list,
      () => remote.list(RelPath.root, cancel: cancel),
    )) {
      return;
    }
    if (!await run(ConnectionStep.createFolder, () async {
      await remote.createFolder(folder, cancel: cancel);
      created = true;
    })) {
      return;
    }
    if (!await run(ConnectionStep.listShowsNew, () async {
      final List<RemoteEntry> all = await remote.list(
        RelPath.root,
        cancel: cancel,
      );
      if (!all.any((RemoteEntry e) => e.name == folderName)) {
        throw const StorageOtherError(hiddenNamesMessage);
      }
    })) {
      return;
    }
    if (!await run(
      ConnectionStep.writeFile,
      () => remote.upload(
        file,
        Stream<List<int>>.value(_probe),
        length: _probe.length,
        cancel: cancel,
      ),
    )) {
      return;
    }
    if (!await run(ConnectionStep.checkSize, () async {
      final RemoteEntry? e = await remote.stat(file, cancel: cancel);
      if (e == null) {
        throw const StorageNotFound('The test file is missing after writing.');
      }
      if (e.size != null && e.size != _probe.length) {
        throw StorageOtherError(
          'The test file has ${e.size} bytes instead of ${_probe.length}.',
        );
      }
    })) {
      return;
    }
    final RelPath renamedFile = folder.child('probe.renamed');
    if (!await run(ConnectionStep.renameFile, () async {
      await remote.rename(file, renamedFile, cancel: cancel);
      file = renamedFile;
    })) {
      return;
    }
    if (!await run(ConnectionStep.renameFolder, () async {
      await remote.rename(folder, renamedFolder, cancel: cancel);
      currentFolder = renamedFolder;
      file = renamedFolder.child('probe.renamed');
    })) {
      return;
    }
    if (!await run(
      ConnectionStep.deleteFile,
      () => remote.delete(file, cancel: cancel),
    )) {
      return;
    }
    if (!await run(ConnectionStep.deleteFolder, () async {
      await remote.delete(currentFolder, cancel: cancel);
      created = false;
    })) {
      return;
    }
  }

  await body();

  final List<String> leftovers = <String>[];
  if (created) {
    // The rename may or may not have happened, so try both names.
    for (final RelPath p in <RelPath>{currentFolder, folder, renamedFolder}) {
      try {
        await remote.delete(p);
      } on StorageNotFound {
        // Not there under this name.
      } on StorageException {
        leftovers.add(p.name);
      }
    }
  }
  return ConnectionTestResult(steps, leftovers);
}
