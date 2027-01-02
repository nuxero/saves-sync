import 'dart:typed_data';

import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'fake_tree.dart';

/// In-memory [RemoteStorage]. Later specs reuse it for engine tests.
class FakeRemoteStorage implements RemoteStorage {
  FakeRemoteStorage({FakeTree? tree}) : tree = tree ?? FakeTree();

  final FakeTree tree;

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    return <RemoteEntry>[
      for (final (String n, bool d, int? s) in tree.list(path))
        RemoteEntry(
          name: n,
          type: d ? EntryType.directory : EntryType.file,
          size: s,
        ),
    ];
  }

  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    tree.createFolder(path);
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
    final BytesBuilder b = BytesBuilder(copy: false);
    await for (final List<int> chunk in data) {
      cancel?.throwIfCancelled();
      b.add(chunk);
      onProgress?.call(b.length);
    }
    cancel?.throwIfCancelled();
    if (b.length != length) {
      throw StorageOtherError('Expected $length bytes, got ${b.length}.');
    }
    tree.putFile(path, b.takeBytes());
  }

  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async* {
    cancel?.throwIfCancelled();
    final Uint8List bytes = tree.read(path);
    const int chunk = 4;
    for (int i = 0; i < bytes.length; i += chunk) {
      cancel?.throwIfCancelled();
      final int end = i + chunk < bytes.length ? i + chunk : bytes.length;
      yield bytes.sublist(i, end);
      onProgress?.call(end);
    }
  }

  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    tree.rename(from, to);
  }

  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    tree.delete(path);
  }

  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    if (!tree.exists(path)) return null;
    final bool dir = tree.isDir(path);
    return RemoteEntry(
      name: path.isRoot ? '' : path.name,
      type: dir ? EntryType.directory : EntryType.file,
      size: dir ? null : tree.size(path),
    );
  }
}
