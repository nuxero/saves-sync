import 'dart:typed_data';

import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

class _Node {
  final bool isDir;
  Uint8List bytes;
  final Map<String, _Node> children = <String, _Node>{};
  _Node.dir() : isDir = true, bytes = Uint8List(0);
  _Node.file(this.bytes) : isDir = false;

  _Node copy() {
    final _Node n = isDir ? _Node.dir() : _Node.file(Uint8List.fromList(bytes));
    for (final MapEntry<String, _Node> e in children.entries) {
      n.children[e.key] = e.value.copy();
    }
    return n;
  }
}

/// In-memory file tree that follows the contract rules of `RemoteStorage` and
/// `FolderAccess`. Shared by the fakes.
class FakeTree {
  FakeTree() : _root = _Node.dir();
  FakeTree._(this._root);

  final _Node _root;

  /// A deep copy, for tests that compare states or restart from one.
  FakeTree clone() => FakeTree._(_root.copy());

  /// Every path below the root (joined by `/`) with its bytes, or null for a
  /// folder. Two trees are equal when their dumps are.
  Map<String, List<int>?> dump() => <String, List<int>?>{
    for (final (RelPath p, bool d, int? _) in walk(RelPath.root))
      p.toString(): d ? null : read(p),
  };

  _Node? _find(RelPath p) {
    _Node? n = _root;
    for (final String s in p.segments) {
      n = (n != null && n.isDir) ? n.children[s] : null;
    }
    return n;
  }

  _Node _need(RelPath p) =>
      _find(p) ?? (throw StorageNotFound('Not found: $p'));

  static bool _isUnder(RelPath p, RelPath ancestor) =>
      p.segments.length > ancestor.segments.length &&
      Iterable<int>.generate(ancestor.segments.length)
          .every((int i) => p.segments[i] == ancestor.segments[i]);

  /// Throws what `putFile` would throw, without writing. For `openWrite`.
  void checkWritable(RelPath p) {
    final RelPath? parent = p.parent;
    if (parent == null) throw const StorageOtherError('Cannot write the root');
    final _Node pn = _need(parent);
    if (!pn.isDir) throw StorageOtherError('Not a folder: $parent');
    if (pn.children[p.name]?.isDir ?? false) {
      throw StorageOtherError('Is a folder: $p');
    }
  }

  bool exists(RelPath p) => _find(p) != null;
  bool isDir(RelPath p) => _find(p)?.isDir ?? false;
  int? size(RelPath p) {
    final _Node? n = _find(p);
    return (n == null || n.isDir) ? null : n.bytes.length;
  }

  List<(String, bool, int?)> list(RelPath p) {
    final _Node n = _need(p);
    if (!n.isDir) throw StorageOtherError('Not a folder: $p');
    return <(String, bool, int?)>[
      for (final MapEntry<String, _Node> e in n.children.entries)
        (e.key, e.value.isDir, e.value.isDir ? null : e.value.bytes.length),
    ];
  }

  void createFolder(RelPath p) {
    final RelPath? parent = p.parent;
    if (parent == null) throw const StorageAlreadyExists('Root exists');
    final _Node pn = _need(parent);
    if (!pn.isDir) throw StorageOtherError('Not a folder: $parent');
    if (pn.children.containsKey(p.name)) {
      throw StorageAlreadyExists('Already exists: $p');
    }
    pn.children[p.name] = _Node.dir();
  }

  void putFile(RelPath p, Uint8List bytes) {
    final RelPath? parent = p.parent;
    if (parent == null) throw const StorageOtherError('Cannot write the root');
    final _Node pn = _need(parent);
    if (!pn.isDir) throw StorageOtherError('Not a folder: $parent');
    final _Node? existing = pn.children[p.name];
    if (existing != null && existing.isDir) {
      throw StorageOtherError('Is a folder: $p');
    }
    pn.children[p.name] = _Node.file(bytes);
  }

  Uint8List read(RelPath p) {
    final _Node n = _need(p);
    if (n.isDir) throw StorageOtherError('Is a folder: $p');
    return Uint8List.fromList(n.bytes);
  }

  void rename(RelPath from, RelPath to) {
    final _Node n = _need(from);
    final RelPath? toParent = to.parent;
    final RelPath? fromParent = from.parent;
    if (toParent == null || fromParent == null) {
      throw const StorageOtherError('Cannot rename the root');
    }
    final _Node dest = _need(toParent);
    if (!dest.isDir) throw StorageOtherError('Not a folder: $toParent');
    if (_isUnder(to, from)) {
      throw StorageOtherError('Cannot move $from into itself.');
    }
    if (dest.children.containsKey(to.name)) {
      throw StorageAlreadyExists('Already exists: $to');
    }
    _need(fromParent).children.remove(from.name);
    dest.children[to.name] = n;
  }

  void delete(RelPath p) {
    final RelPath? parent = p.parent;
    _need(p);
    if (parent == null) {
      throw const StorageOtherError('Cannot delete the folder itself.');
    }
    _need(parent).children.remove(p.name);
  }

  /// All descendants as relative paths, depth first.
  Iterable<(RelPath, bool, int?)> walk(RelPath p) sync* {
    final _Node n = _need(p);
    for (final MapEntry<String, _Node> e in n.children.entries) {
      final RelPath c = p.child(e.key);
      yield (c, e.value.isDir, e.value.isDir ? null : e.value.bytes.length);
      if (e.value.isDir) yield* walk(c);
    }
  }
}
