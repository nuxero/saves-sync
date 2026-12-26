/// Local folder access contract.
///
/// Implemented in spec `folder-access` for Linux paths and Android tree URIs.
/// It serves game target folders and storage folder remotes. The overlap check
/// (R3.10, R3.11) and permission handling are specified there. Failures are
/// [StorageException]s; lost permission is [StorageAccessLost] (R3.7).
library;

import 'package:meta/meta.dart';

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
  void add(List<int> data);
  Future<void> close();
}

abstract interface class FolderAccess {
  /// Every file and folder below [root], recursively, as relative paths.
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel});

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

  /// Null when [path] does not exist.
  Future<FolderEntry?> stat(FolderRef root, RelPath path);

  /// Free bytes on the volume of [root]. Null where unsupported (R6.4).
  Future<int?> freeSpace(FolderRef root);
}
