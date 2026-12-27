/// Maps Linux file system errors to [StorageException]s (FA7, design 3.7).
library;

import 'dart:io';

import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';

// Linux errno values. `OSError.errorCode` holds them on Linux.
const int eperm = 1;
const int enoent = 2;
const int eio = 5;
const int enxio = 6;
const int eacces = 13;
const int eexist = 17;
const int exdev = 18;
const int enodev = 19;
const int enotdir = 20;
const int eisdir = 21;
const int enospc = 28;
const int erofs = 30;
const int enotempty = 39;
const int estale = 116;

const String _permissionMessage =
    'Save Sync lost access to this folder. Pick the folder again.';
const String _unavailableMessage =
    'The folder or drive is not available. Connect the drive, '
    'or pick the folder again.';

StorageAccessLost accessLost(AccessLostReason reason, {Object? cause}) =>
    StorageAccessLost(
      reason == AccessLostReason.permission
          ? _permissionMessage
          : _unavailableMessage,
      reason: reason,
      cause: cause,
    );

/// Why [root] cannot be used, or null when it is a folder the app can enter
/// and list.
///
/// Only calls that throw the real error are used: `FileSystemEntity.type`
/// says "not found" for every failed lookup, so an existing folder behind a
/// folder without permission would look missing instead of not permitted.
Future<AccessLostReason?> rootProblem(String root) async {
  try {
    // Looking up `<root>/.` makes the kernel enter the root, which needs
    // search (x) permission on it and on every folder above it (EACCES).
    // `realpath` would not do: it drops `.` without entering the folder. A
    // reachable folder answers EISDIR; a missing root ENOENT, a file ENOTDIR.
    try {
      await File('$root/.').length();
    } on FileSystemException catch (e) {
      if (e.osError?.errorCode != eisdir) rethrow;
    }
    // Opening the listing is what fails when read permission is missing.
    await for (final FileSystemEntity _ in Directory(root).list()) {
      break;
    }
    return null;
  } on FileSystemException catch (e) {
    final int? code = e.osError?.errorCode;
    return code == eacces || code == eperm
        ? AccessLostReason.permission
        : AccessLostReason.unavailable;
  }
}

/// Turns [e] into the exception to throw. [rel] is the path inside the root, for
/// the message. Never puts an absolute path in a message (FA7.5).
Future<StorageException> mapFileSystemException(
  FileSystemException e, {
  required String root,
  required RelPath rel,
  required String action,
}) async {
  final int? code = e.osError?.errorCode;
  const Set<int> ambiguous = <int>{
    eperm,
    enoent,
    eio,
    enxio,
    eacces,
    enodev,
    enotdir,
    estale,
  };
  if (code == null || ambiguous.contains(code)) {
    final AccessLostReason? problem = await rootProblem(root);
    if (problem != null) return accessLost(problem, cause: e);
  }
  final String where = rel.isRoot ? 'the folder' : '"$rel"';
  switch (code) {
    case enoent:
      return StorageNotFound('Not found: $where.', cause: e);
    case eexist:
    case enotempty:
      return StorageAlreadyExists('$where already exists.', cause: e);
    case eacces:
    case eperm:
      return StorageOtherError('No permission for $where.', cause: e);
    case enotdir:
      return StorageOtherError('$where is not a folder.', cause: e);
    case eisdir:
      return StorageOtherError('$where is a folder.', cause: e);
    case enospc:
      return StorageOtherError(
        'The drive is full. Free some space and try again.',
        cause: e,
      );
    case erofs:
      return StorageOtherError(
        'The folder is read-only. Choose a folder that can be written to.',
        cause: e,
      );
    case exdev:
      return StorageOtherError(
        'Cannot move $where to another drive.',
        cause: e,
      );
    default:
      return StorageOtherError('Could not $action $where.', cause: e);
  }
}
