/// Scans the target folder into a plan (spec `push`, PU4, design 4).
library;

import 'package:meta/meta.dart';

import '../platform/folder_access.dart';
import '../platform/storage_common.dart';
import 'sync_error.dart';

/// Limits of a push. Tests lower them.
@immutable
final class PushLimits {
  const PushLimits({
    this.parallelUploads = 3,
    this.parallelChecks = 3,
    this.maxFiles = 100000,
    this.maxDepth = 64,
  });

  /// Uploads at once (design D4).
  final int parallelUploads;

  /// `list` calls at once while checking the partial folder.
  final int parallelChecks;
  final int maxFiles;
  final int maxDepth;
}

/// Thrown inside the engine to end a push with a typed error.
final class PushAbort implements Exception {
  const PushAbort(this.error);
  final SyncError error;

  @override
  String toString() => 'PushAbort(${error.kind.name})';
}

@immutable
final class PlannedFile {
  const PlannedFile(this.path, this.size);
  final RelPath path;
  final int size;

  @override
  String toString() => 'PlannedFile($path, $size)';
}

final class PushPlan {
  PushPlan(Iterable<RelPath> folders, Iterable<PlannedFile> files)
    : folders = List<RelPath>.unmodifiable(folders),
      files = List<PlannedFile>.unmodifiable(files),
      totalBytes = files.fold<int>(0, (int a, PlannedFile f) => a + f.size);

  /// Every folder, parents first. Includes folders that hold no file.
  final List<RelPath> folders;
  final List<PlannedFile> files;
  final int totalBytes;

  bool get hasFiles => files.isNotEmpty;
}

/// Reads the target folder once with `walk` and keeps the plan. Reads no file
/// contents. Throws [PushAbort] for a target that is too big or a file whose
/// size is unknown, and [StorageException]s from the folder (lost access).
Future<PushPlan> scanTarget(
  FolderReader target,
  FolderRef root, {
  PushLimits limits = const PushLimits(),
  CancelToken? cancel,
}) async {
  final List<RelPath> folders = <RelPath>[];
  final List<PlannedFile> files = <PlannedFile>[];
  await for (final FolderEntry e in target.walk(root, cancel: cancel)) {
    cancel?.throwIfCancelled();
    if (e.path.segments.length > limits.maxDepth) {
      throw const PushAbort(SyncError.targetTooLarge);
    }
    if (e.type == EntryType.directory) {
      folders.add(e.path);
      continue;
    }
    if (files.length >= limits.maxFiles) {
      throw const PushAbort(SyncError.targetTooLarge);
    }
    int? size = e.size;
    if (size == null) {
      final FolderEntry? s = await target.stat(root, e.path);
      size = s?.size;
    }
    if (size == null) throw const PushAbort(SyncError.sizeUnknown);
    files.add(PlannedFile(e.path, size));
  }
  cancel?.throwIfCancelled();
  return PushPlan(folders, files);
}
