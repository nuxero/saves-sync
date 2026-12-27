/// Remote storage contract.
///
/// Implemented in spec `folder-access` (storage folder remotes) and spec
/// `webdav-remote` (WebDAV). All paths are relative to the remote's base path.
/// Failures are [StorageException]s.
library;

import 'package:meta/meta.dart';

import 'storage_common.dart';

@immutable
final class RemoteEntry {
  final String name;
  final EntryType type;

  /// Bytes. Null for folders or when the server does not say.
  final int? size;
  final DateTime? modified;

  const RemoteEntry({
    required this.name,
    required this.type,
    this.size,
    this.modified,
  });

  @override
  bool operator ==(Object other) =>
      other is RemoteEntry &&
      other.name == name &&
      other.type == type &&
      other.size == size &&
      other.modified == modified;

  @override
  int get hashCode => Object.hash(name, type, size, modified);

  @override
  String toString() => 'RemoteEntry($name, ${type.name}, $size)';
}

abstract interface class RemoteStorage {
  /// Direct children of [path]. Throws StorageNotFound if [path] is missing.
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel});

  /// Creates one folder. The parent must exist (StorageNotFound otherwise).
  /// Throws StorageAlreadyExists if [path] exists.
  Future<void> createFolder(RelPath path, {CancelToken? cancel});

  /// Streams [data] into a file of exactly [length] bytes. Replaces an
  /// existing file. The parent must exist. Throws StorageOtherError if the
  /// stream does not deliver exactly [length] bytes.
  ///
  /// An implementation checks the size of the stored file where the storage
  /// can report it (R4.4), and throws StorageOtherError when it differs.
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  });

  /// Streams the content of a file. Errors arrive through the stream.
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  });

  /// Renames a file or folder. Never overwrites: throws StorageAlreadyExists
  /// if [to] exists, StorageNotFound if [from] or the parent of [to] is missing.
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel});

  /// Deletes a file, or a folder with everything in it.
  /// Throws StorageNotFound if missing.
  Future<void> delete(RelPath path, {CancelToken? cancel});

  /// Null when [path] does not exist.
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel});
}
