import 'dart:typed_data';

import 'package:save_sync/platform/storage_common.dart';

import 'fake_folder_access.dart';
import 'fake_tree.dart';

/// Builders for target folders on a [FakeFolderAccess] (spec `push`, task 3).
/// They return the files they made, as path to bytes, so a test can compare
/// them with what a push wrote.

/// Deterministic bytes for a file: the same [seed] and [size] give the same
/// bytes, and different seeds differ.
Uint8List bytesOf(int seed, int size) {
  final Uint8List b = Uint8List(size);
  for (int i = 0; i < size; i++) {
    b[i] = (seed * 31 + i * 7 + (i >> 8)) & 0xff;
  }
  return b;
}

/// A small, awkward target: nested folders, an empty folder, a 0-byte file,
/// a file that is bigger than one read chunk, spaces and non-ASCII names.
/// Returns the expected files (`a/b` style keys).
Map<String, Uint8List> buildSmallTarget(FakeFolderAccess fa, String locator) {
  final FakeTree t = fa.roots.putIfAbsent(locator, FakeTree.new);
  final Map<String, Uint8List> files = <String, Uint8List>{};
  void folder(String p) => t.createFolder(RelPath(p.split('/')));
  void file(String p, Uint8List b) {
    t.putFile(RelPath(p.split('/')), b);
    files[p] = b;
  }

  folder('slots');
  folder('slots/deep');
  folder('slots/deep/deeper');
  folder('empty');
  folder('with space');
  folder('名前');
  file('profile.sav', bytesOf(1, 1000));
  file('zero.bin', Uint8List(0));
  file('big.bin', bytesOf(2, 600 * 1024));
  file('slots/one.sav', bytesOf(3, 10));
  file('slots/deep/deeper/two.sav', bytesOf(4, 77));
  file('with space/a b.txt', bytesOf(5, 5));
  file('名前/ファイル.dat', bytesOf(6, 321));
  return files;
}

/// [files] files in folders of [perFolder]: `d0/f0.bin` and so on, sizes
/// `i % 1000`. Returns the number of bytes.
int buildManyFilesTarget(
  FakeFolderAccess fa,
  String locator, {
  int files = 10000,
  int perFolder = 100,
}) {
  final FakeTree t = fa.roots.putIfAbsent(locator, FakeTree.new);
  int total = 0;
  for (int i = 0; i < files; i++) {
    final String d = 'd${i ~/ perFolder}';
    if (i % perFolder == 0) t.createFolder(RelPath(<String>[d]));
    final int size = i % 1000;
    total += size;
    t.putFile(RelPath(<String>[d, 'f$i.bin']), bytesOf(i, size));
  }
  return total;
}
