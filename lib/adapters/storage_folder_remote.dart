/// A storage folder as a remote (spec `folder-access`, design section 8).
library;

import '../platform/folder_access.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';

final class StorageFolderRemote implements RemoteStorage {
  StorageFolderRemote(this._access, this._root);

  final FolderAccess _access;
  final FolderRef _root;

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final List<FolderEntry> entries = await _access.list(
      _root,
      path,
      cancel: cancel,
    );
    return <RemoteEntry>[
      for (final FolderEntry e in entries)
        RemoteEntry(name: e.path.name, type: e.type, size: e.size),
    ];
  }

  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    await _access.createFolder(_root, path);
  }

  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final ByteSink sink = await _access.openWrite(_root, path, overwrite: true);
    int written = 0;
    bool failed = true;
    try {
      // `map`, not an `async*` wrapper: cancelling an `async*` stream that
      // waits in `await for` does not reach the source until it sends again,
      // so a cancel during a silent source would hang.
      final Stream<List<int>> counted = data.map((List<int> chunk) {
        written += chunk.length;
        if (written > length) {
          throw StorageOtherError(
            'The data for "$path" is longer than the expected $length bytes.',
          );
        }
        return chunk;
      });

      await pipeToSink(counted, sink, cancel: cancel, onProgress: onProgress);
      if (written != length) {
        throw StorageOtherError(
          'The data for "$path" is $written bytes instead of $length.',
        );
      }
      await sink.close();
      failed = false;
    } finally {
      if (failed) {
        try {
          await sink.close();
        } catch (_) {
          // The first error is the one that matters.
        }
        try {
          await _access.delete(_root, path);
        } catch (_) {
          // Best effort: the caller removes the partial snapshot anyway.
        }
      }
    }
  }

  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async* {
    cancel?.throwIfCancelled();
    int done = 0;
    await for (final List<int> chunk in _access.openRead(_root, path)) {
      cancel?.throwIfCancelled();
      done += chunk.length;
      onProgress?.call(done);
      yield chunk;
    }
    // A cancel during the last chunk (for example from onProgress) still counts.
    cancel?.throwIfCancelled();
  }

  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    await _access.rename(_root, from, to);
  }

  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    await _access.delete(_root, path);
  }

  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final FolderEntry? e = await _access.stat(_root, path);
    if (e == null) return null;
    return RemoteEntry(
      name: path.isRoot ? '' : path.name,
      type: e.type,
      size: e.size,
    );
  }
}
