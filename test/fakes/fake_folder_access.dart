import 'dart:typed_data';

import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'fake_tree.dart';

/// In-memory [FolderAccess]. One tree per root locator.
class FakeFolderAccess implements FolderAccess {
  final Map<String, FakeTree> roots = <String, FakeTree>{};
  final Set<String> lostAccess = <String>{};
  int? free;

  FakeTree _tree(FolderRef r) {
    if (lostAccess.contains(r.locator)) {
      throw const StorageAccessLost('Pick the folder again.');
    }
    return roots.putIfAbsent(r.locator, FakeTree.new);
  }

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) async* {
    cancel?.throwIfCancelled();
    for (final (RelPath p, bool d, int? s) in _tree(root).walk(RelPath.root)) {
      cancel?.throwIfCancelled();
      yield FolderEntry(
        path: p,
        type: d ? EntryType.directory : EntryType.file,
        size: s,
      );
    }
  }

  @override
  Stream<List<int>> openRead(FolderRef root, RelPath file) async* {
    yield _tree(root).read(file);
  }

  @override
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  }) async {
    final FakeTree t = _tree(root);
    t.checkWritable(file);
    if (!overwrite && t.exists(file)) {
      throw StorageAlreadyExists('Already exists: $file');
    }
    return _Sink(t, file);
  }

  @override
  Future<void> createFolder(FolderRef root, RelPath path) async =>
      _tree(root).createFolder(path);

  @override
  Future<void> rename(FolderRef root, RelPath from, RelPath to) async =>
      _tree(root).rename(from, to);

  @override
  Future<void> delete(FolderRef root, RelPath path) async =>
      _tree(root).delete(path);

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) async {
    final FakeTree t = _tree(root);
    if (!t.exists(path)) return null;
    final bool d = t.isDir(path);
    return FolderEntry(
      path: path,
      type: d ? EntryType.directory : EntryType.file,
      size: t.size(path),
    );
  }

  @override
  Future<int?> freeSpace(FolderRef root) async {
    _tree(root);
    return free;
  }
}

class _Sink implements ByteSink {
  final FakeTree _tree;
  final RelPath _path;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  _Sink(this._tree, this._path);

  @override
  void add(List<int> data) => _buf.add(data);

  @override
  Future<void> close() async => _tree.putFile(_path, _buf.takeBytes());
}
