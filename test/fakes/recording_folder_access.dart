import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';

/// Wraps a [FolderAccess], records every call and fails the test on any write
/// call (spec `push`, PU11.1, R4.10). It is a `FolderAccess`, so it can also
/// be given to code that must not write.
class RecordingFolderAccess implements FolderAccess {
  RecordingFolderAccess(this.inner);

  final FolderAccess inner;

  /// `method` or `method(path)` in order.
  final List<String> calls = <String>[];

  /// Names of the write methods that were called.
  final List<String> writes = <String>[];

  /// Calls whose name starts with [method].
  List<String> callsOf(String method) => <String>[
    for (final String c in calls)
      if (c == method || c.startsWith('$method(')) c,
  ];

  Never _write(String name) {
    writes.add(name);
    fail('Write call on a folder that must stay unchanged: $name');
  }

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) {
    calls.add('walk');
    return inner.walk(root, cancel: cancel);
  }

  @override
  Future<List<FolderEntry>> list(
    FolderRef root,
    RelPath folder, {
    CancelToken? cancel,
  }) {
    calls.add('list($folder)');
    return inner.list(root, folder, cancel: cancel);
  }

  @override
  Stream<List<int>> openRead(FolderRef root, RelPath file) {
    calls.add('openRead($file)');
    return inner.openRead(root, file);
  }

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) {
    calls.add('stat($path)');
    return inner.stat(root, path);
  }

  @override
  Future<int?> freeSpace(FolderRef root) {
    calls.add('freeSpace');
    return inner.freeSpace(root);
  }

  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) {
    calls.add('compare');
    return inner.compare(a, b);
  }

  @override
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  }) => _write('openWrite');

  @override
  Future<void> createFolder(FolderRef root, RelPath path) =>
      _write('createFolder');

  @override
  Future<void> rename(FolderRef root, RelPath from, RelPath to) =>
      _write('rename');

  @override
  Future<void> delete(FolderRef root, RelPath path) => _write('delete');
}
