import 'dart:async';
import 'dart:typed_data';

import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

/// Builders for game folders with snapshots, partials and look-alike names
/// (spec `snapshot-listing`, design 12.2), and for the 10,000-file tree.
/// They only use the [RemoteStorage] interface, so they build the same tree
/// on a fake, a temporary folder and a WebDAV server.

enum NameClass { snapshot, partial, ignored }

/// One entry of the look-alike table.
final class NameRow {
  const NameRow(
    this.name,
    this.expected, {
    this.isDir = true,
    this.portable = true,
  });
  final String name;
  final NameClass expected;
  final bool isDir;

  /// False for names some servers refuse (`:`, a trailing space, full-width
  /// digits). The server tests leave these out.
  final bool portable;
}

final String _name24 = 'a' * 24;
final String _name25 = 'a' * 25;

final List<NameRow> lookAlikeRows = <NameRow>[
  const NameRow('2025-01-12_14-30-05_handheld', NameClass.snapshot),
  const NameRow('2025-01-12_14-30-05_a', NameClass.snapshot),
  NameRow('2025-03-01_00-00-00_$_name24', NameClass.snapshot),
  const NameRow('2025-01-12_14-30-05_-', NameClass.snapshot),
  const NameRow('.partial-2025-01-15_08-00-00_laptop', NameClass.partial),
  const NameRow('2025-01-13_10-00-00_laptop', NameClass.ignored, isDir: false),
  const NameRow(
    '.partial-.partial-2025-01-15_08-00-00_laptop',
    NameClass.ignored,
  ),
  const NameRow('.partial-garbage', NameClass.ignored),
  const NameRow('2025-02-30_10-00-00_laptop', NameClass.ignored),
  const NameRow('2025-13-01_10-00-00_laptop', NameClass.ignored),
  const NameRow('2025-01-12_24-00-00_laptop', NameClass.ignored),
  const NameRow('2025-01-12_14-30-60_laptop', NameClass.ignored),
  const NameRow('0000-01-01_00-00-00_laptop', NameClass.ignored),
  const NameRow('2025-1-12_14-30-05_laptop', NameClass.ignored),
  const NameRow('2025-01-12_14-30-05_Laptop', NameClass.ignored),
  const NameRow(
    '2025-01-12_14-30-05_laptop ',
    NameClass.ignored,
    portable: false,
  ),
  const NameRow('2025-01-12_14-30-05_laptop.zip', NameClass.ignored),
  const NameRow('2025-01-12 14-30-05_laptop', NameClass.ignored),
  const NameRow(
    '2025-01-12_14:30:05_laptop',
    NameClass.ignored,
    portable: false,
  ),
  NameRow('2025-01-12_14-30-05_$_name25', NameClass.ignored),
  const NameRow(
    '\uFF12\uFF10\uFF12\uFF15-01-12_14-30-05_laptop',
    NameClass.ignored,
    portable: false,
  ),
  const NameRow('.save-sync-test-0a1b2c', NameClass.ignored),
  const NameRow('snapshots', NameClass.ignored),
  const NameRow('_', NameClass.ignored),
];

Iterable<NameRow> rowsOf(NameClass c, {bool portableOnly = false}) =>
    lookAlikeRows.where(
      (NameRow r) => r.expected == c && (!portableOnly || r.portable),
    );

/// Creates [path] and every parent. Ignores folders that exist.
Future<void> mkdirs(RemoteStorage s, RelPath path) async {
  for (int i = 1; i <= path.segments.length; i++) {
    try {
      await s.createFolder(RelPath(path.segments.take(i)));
    } on StorageAlreadyExists {
      // Fine.
    }
  }
}

/// Uploads a file of [size] zero bytes.
Future<void> putFile(RemoteStorage s, RelPath path, int size) =>
    s.upload(path, Stream<List<int>>.value(Uint8List(size)), length: size);

/// A file of a snapshot: a path below the snapshot folder and a size.
typedef SnapFile = (String path, int size);

/// Creates a snapshot folder [name] under [game] with [files].
Future<void> putSnapshot(
  RemoteStorage s,
  RelPath game,
  String name, {
  List<SnapFile> files = const <SnapFile>[],
}) async {
  final RelPath snap = game.child(name);
  await mkdirs(s, snap);
  for (final SnapFile f in files) {
    final List<String> parts = f.$1.split('/');
    final RelPath file = RelPath(<String>[...snap.segments, ...parts]);
    final RelPath? parent = file.parent;
    if (parent != null) await mkdirs(s, parent);
    await putFile(s, file, f.$2);
  }
}

/// Builds the game folder of the look-alike table. Every snapshot row gets
/// one file of 10 bytes and one nested file of 5 bytes; the partial gets a
/// file. [portableOnly] leaves out names that some servers refuse.
Future<void> buildLookAlikeGameFolder(
  RemoteStorage s,
  RelPath game, {
  bool portableOnly = false,
  bool Function(NameRow row)? include,
}) async {
  await mkdirs(s, game);
  for (final NameRow r in lookAlikeRows) {
    if (portableOnly && !r.portable) continue;
    if (include != null && !include(r)) continue;
    final RelPath p = game.child(r.name);
    if (!r.isDir) {
      await putFile(s, p, 3);
    } else if (r.expected == NameClass.snapshot) {
      await putSnapshot(
        s,
        game,
        r.name,
        files: const <SnapFile>[('save.dat', 10), ('slot/extra.dat', 5)],
      );
    } else {
      await mkdirs(s, p);
      await putFile(s, p.child('half.dat'), 1);
    }
  }
}

/// Expected counts and totals of one snapshot of [buildBigTree].
typedef BigSnapshot = ({String name, int files, int bytes});

/// A game folder with [snapshots] snapshots of [filesPerSnapshot] files each,
/// in folders of [filesPerFolder]. File `k` of a snapshot is `d<k ~/ per>/f<k>.dat`
/// with `k % 1000` bytes. Returns the expectation, newest first. Uploads
/// [parallel] files at once. With the defaults: 5 x 2,000 = 10,000 files.
Future<List<BigSnapshot>> buildBigTree(
  RemoteStorage s,
  RelPath game, {
  int snapshots = 5,
  int filesPerSnapshot = 2000,
  int filesPerFolder = 100,
  int parallel = 1,
}) async {
  await mkdirs(s, game);
  final List<BigSnapshot> out = <BigSnapshot>[];
  for (int i = 0; i < snapshots; i++) {
    final String name = '2025-02-0${i + 1}_10-00-00_laptop';
    final RelPath snap = game.child(name);
    await mkdirs(s, snap);
    int bytes = 0;
    final int folders =
        (filesPerSnapshot + filesPerFolder - 1) ~/ filesPerFolder;
    for (int d = 0; d < folders; d++) {
      await mkdirs(s, snap.child('d$d'));
    }
    final List<Future<void> Function()> jobs = <Future<void> Function()>[];
    for (int k = 0; k < filesPerSnapshot; k++) {
      final int size = k % 1000;
      bytes += size;
      final RelPath file = snap
          .child('d${k ~/ filesPerFolder}')
          .child('f$k.dat');
      jobs.add(() => putFile(s, file, size));
    }
    await _runParallel(jobs, parallel);
    out.add((name: name, files: filesPerSnapshot, bytes: bytes));
  }
  return out.reversed.toList();
}

Future<void> _runParallel(
  List<Future<void> Function()> jobs,
  int parallel,
) async {
  int next = 0;
  Future<void> worker() async {
    while (next < jobs.length) {
      final int i = next++;
      await jobs[i]();
    }
  }

  await Future.wait(<Future<void>>[
    for (int i = 0; i < parallel; i++) worker(),
  ]);
}

/// A snapshot name for tests: `2025-01-<day>_10-00-00_<device>`.
SnapshotName snapName(int day, [String device = 'laptop']) =>
    SnapshotName(DateTime.utc(2025, 1, day, 10), device);
