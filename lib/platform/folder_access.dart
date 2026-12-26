/// Local folder access contract.
///
/// Implemented in spec `folder-access` for Linux paths and Android tree URIs
/// (`LocalFolderAccess`, `AndroidFolderAccess`). It serves game target folders
/// and storage folder remotes. Failures are [StorageException]s; lost
/// permission is [StorageAccessLost] (R3.7).
library;

import 'package:meta/meta.dart';

import '../domain/rules/folder_overlap.dart';
import 'storage_common.dart';

/// Opaque folder locator: a path on Linux, a tree URI on Android.
@immutable
final class FolderRef {
  final String locator;
  const FolderRef(this.locator);

  @override
  bool operator ==(Object other) =>
      other is FolderRef && other.locator == locator;

  @override
  int get hashCode => locator.hashCode;

  @override
  String toString() => 'FolderRef($locator)';
}

@immutable
final class FolderEntry {
  final RelPath path;
  final EntryType type;
  final int? size;
  const FolderEntry({required this.path, required this.type, this.size});

  @override
  bool operator ==(Object other) =>
      other is FolderEntry &&
      other.path == path &&
      other.type == type &&
      other.size == size;

  @override
  int get hashCode => Object.hash(path, type, size);

  @override
  String toString() => 'FolderEntry($path, ${type.name}, $size)';
}

/// Write side of a file. Keeps this layer free of `dart:io`.
abstract interface class ByteSink {
  /// Queues [data] for writing. The caller must not change [data] afterwards.
  /// Errors surface from [flush] and [close], not here.
  void add(List<int> data);

  /// Completes when everything added so far has been handed to the platform.
  /// Throws the first write error. Streaming callers await it after each
  /// chunk, so a slow drive slows the source instead of filling memory (R10.1).
  Future<void> flush();

  /// Flushes, makes the data durable where the platform can, and closes.
  /// Throws the first write error. Safe to call once.
  Future<void> close();
}

abstract interface class FolderAccess {
  /// Every file and folder below [root], recursively, as relative paths.
  ///
  /// A folder is yielded before its contents. The root is not yielded.
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel});

  /// Direct children of [folder]. Throws StorageNotFound if [folder] is
  /// missing and StorageOtherError if it is a file.
  Future<List<FolderEntry>> list(
    FolderRef root,
    RelPath folder, {
    CancelToken? cancel,
  });

  Stream<List<int>> openRead(FolderRef root, RelPath file);

  /// Opens [file] for writing. The parent must exist. Throws
  /// StorageAlreadyExists if the file exists and [overwrite] is false.
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  });

  Future<void> createFolder(FolderRef root, RelPath path);

  /// Never overwrites.
  Future<void> rename(FolderRef root, RelPath from, RelPath to);

  /// A file, or a folder with everything in it.
  Future<void> delete(FolderRef root, RelPath path);

  /// Null when [path] does not exist. `stat(root, RelPath.root)` is the access
  /// check: it returns the root entry or throws StorageAccessLost (R3.7).
  Future<FolderEntry?> stat(FolderRef root, RelPath path);

  /// Free bytes on the volume of [root]. Null where unsupported (R6.4).
  Future<int?> freeSpace(FolderRef root);

  /// How [a] and [b] relate (R3.10). Reads no file contents. Returns
  /// [FolderRelation.unknown] when the app cannot tell; callers treat that as
  /// overlapping (R3.11).
  Future<FolderRelation> compare(FolderRef a, FolderRef b);
}

/// Copies [data] into [sink] chunk by chunk, awaiting [ByteSink.flush] after
/// each one, so memory stays bounded. Does not close [sink]. Throws
/// [StorageCancelled] when [cancel] fires. [onProgress] gets the total bytes
/// written so far.
Future<void> pipeToSink(
  Stream<List<int>> data,
  ByteSink sink, {
  CancelToken? cancel,
  ProgressCallback? onProgress,
}) async {
  int done = 0;
  await for (final List<int> chunk in data) {
    cancel?.throwIfCancelled();
    sink.add(chunk);
    await sink.flush();
    done += chunk.length;
    onProgress?.call(done);
  }
  cancel?.throwIfCancelled();
}
