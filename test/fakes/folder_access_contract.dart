import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

/// Rules every [FolderAccess] must follow. Run against the fake, against
/// `LocalFolderAccess` on a temporary folder, and against `AndroidFolderAccess`
/// in the emulator tests (`integration_test/`).
///
/// [make] returns a fresh access object and an empty, reachable root.
void folderAccessContract(
  Future<(FolderAccess, FolderRef)> Function() make, {
  Future<void> Function()? tearDown,
}) {
  late FolderAccess fa;
  late FolderRef root;
  setUp(() async {
    final (FolderAccess a, FolderRef r) = await make();
    fa = a;
    root = r;
  });
  if (tearDown != null) {
    // ignore: unnecessary_lambdas
    tearDownAll(() => tearDown());
  }

  RelPath rp(String s) => RelPath(s.split('/'));

  Future<void> write(
    String path,
    List<int> bytes, {
    bool overwrite = false,
  }) async {
    final ByteSink s = await fa.openWrite(root, rp(path), overwrite: overwrite);
    s.add(bytes);
    await s.close();
  }

  Future<List<int>> read(String path) async {
    final BytesBuilder b = BytesBuilder();
    await for (final List<int> c in fa.openRead(root, rp(path))) {
      expect(c.length, lessThanOrEqualTo(1024 * 1024));
      b.add(c);
    }
    return b.takeBytes();
  }

  group('access and stat', () {
    test('stat of the root is a folder', () async {
      final FolderEntry? e = await fa.stat(root, RelPath.root);
      expect(e, isNotNull);
      expect(e!.type, EntryType.directory);
    });
    test('stat of a missing path is null', () async {
      expect(await fa.stat(root, rp('nope')), isNull);
      expect(await fa.stat(root, rp('nope/deeper')), isNull);
    });
    test('stat reports file size and folder type', () async {
      await fa.createFolder(root, rp('d'));
      await write('d/f', [1, 2, 3, 4, 5]);
      final FolderEntry? f = await fa.stat(root, rp('d/f'));
      expect(f!.type, EntryType.file);
      expect(f.size, 5);
      expect((await fa.stat(root, rp('d')))!.type, EntryType.directory);
    });
  });

  group('walk and list', () {
    test('an empty root has no entries', () async {
      expect(await fa.walk(root).toList(), isEmpty);
      expect(await fa.list(root, RelPath.root), isEmpty);
    });

    test('walk yields everything, folders before their contents', () async {
      await fa.createFolder(root, rp('a'));
      await fa.createFolder(root, rp('a/c'));
      await fa.createFolder(root, rp('empty'));
      await write('a/b.txt', [1, 2, 3]);
      await write('a/c/d.bin', List<int>.filled(1000, 7));
      await write('e.txt', []);
      final List<FolderEntry> all = await fa.walk(root).toList();
      final Map<String, FolderEntry> by = <String, FolderEntry>{
        for (final FolderEntry e in all) e.path.toString(): e,
      };
      expect(by.keys.toSet(), {
        'a',
        'a/b.txt',
        'a/c',
        'a/c/d.bin',
        'empty',
        'e.txt',
      });
      expect(all, hasLength(6));
      expect(by['a/b.txt']!.size, 3);
      expect(by['a/c/d.bin']!.size, 1000);
      expect(by['e.txt']!.size, 0);
      expect(by['a']!.type, EntryType.directory);
      final List<String> order = all.map((e) => e.path.toString()).toList();
      expect(order.indexOf('a'), lessThan(order.indexOf('a/b.txt')));
      expect(order.indexOf('a'), lessThan(order.indexOf('a/c')));
      expect(order.indexOf('a/c'), lessThan(order.indexOf('a/c/d.bin')));
    });

    test('list returns direct children only', () async {
      await fa.createFolder(root, rp('a'));
      await fa.createFolder(root, rp('a/c'));
      await write('a/b.txt', [1]);
      await write('a/c/d', [1]);
      final List<FolderEntry> l = await fa.list(root, rp('a'));
      expect(l.map((e) => e.path.toString()).toSet(), {'a/b.txt', 'a/c'});
    });

    test('names with spaces, dots and unicode survive', () async {
      for (final String n in ['with space', '.hidden', 'ハデス', 'a.b.c', '-x']) {
        await write(n, [1]);
      }
      final Set<String> names = (await fa.walk(root).toList())
          .map((e) => e.path.toString())
          .toSet();
      expect(names, {'with space', '.hidden', 'ハデス', 'a.b.c', '-x'});
    });

    test('list of a missing folder is StorageNotFound', () async {
      await expectLater(
        fa.list(root, rp('nope')),
        throwsA(isA<StorageNotFound>()),
      );
    });

    test('list of a file is StorageOtherError', () async {
      await write('f', [1]);
      await expectLater(
        fa.list(root, rp('f')),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test('a cancelled token stops walk and list', () async {
      await write('a', [1]);
      final CancelToken t = CancelToken()..cancel();
      await expectLater(
        fa.walk(root, cancel: t).toList(),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        fa.list(root, RelPath.root, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
    });

    test('a cancel while handling an entry stops the walk (FA5.10)', () async {
      // Two files in the root and no folder: the cancel must be seen between
      // entries and at the end, not only when the next folder is listed.
      await write('a', [1]);
      await write('b', [2]);
      final CancelToken t = CancelToken();
      final List<FolderEntry> seen = <FolderEntry>[];
      await expectLater(
        fa.walk(root, cancel: t).forEach((FolderEntry e) {
          seen.add(e);
          t.cancel();
        }),
        throwsA(isA<StorageCancelled>()),
      );
      expect(seen, hasLength(1));
    });

    test('a cancel on the last entry still ends in StorageCancelled', () async {
      await write('a', [1]);
      final CancelToken t = CancelToken();
      await expectLater(
        fa.walk(root, cancel: t).forEach((_) => t.cancel()),
        throwsA(isA<StorageCancelled>()),
      );
    });
  });

  group('read and write', () {
    test('round trip of several chunks', () async {
      final Random rnd = Random(7);
      final Uint8List data = Uint8List.fromList(
        List<int>.generate(3 * 1024 * 1024 + 123, (_) => rnd.nextInt(256)),
      );
      final ByteSink s = await fa.openWrite(root, rp('big'));
      for (int i = 0; i < data.length; i += 700000) {
        s.add(data.sublist(i, min(i + 700000, data.length)));
        await s.flush();
      }
      await s.close();
      expect((await fa.stat(root, rp('big')))!.size, data.length);
      expect(await read('big'), data);
    });

    test('an empty file', () async {
      await write('empty', []);
      expect(await read('empty'), isEmpty);
      expect((await fa.stat(root, rp('empty')))!.size, 0);
    });

    test('openWrite refuses to overwrite unless asked', () async {
      await write('a', [1, 2, 3]);
      await expectLater(
        fa.openWrite(root, rp('a')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect(await read('a'), [1, 2, 3]);
      await write('a', [9], overwrite: true);
      expect(await read('a'), [9]);
    });

    test('openWrite with overwrite on a missing file creates it', () async {
      await write('new', [4], overwrite: true);
      expect(await read('new'), [4]);
    });

    test('openWrite needs the parent folder', () async {
      await expectLater(
        fa.openWrite(root, rp('nope/f')),
        throwsA(isA<StorageNotFound>()),
      );
    });

    test('openWrite onto a folder fails', () async {
      await fa.createFolder(root, rp('d'));
      await expectLater(
        fa.openWrite(root, rp('d'), overwrite: true),
        throwsA(isA<StorageException>()),
      );
    });

    test('openRead of a missing file is StorageNotFound', () async {
      await expectLater(
        fa.openRead(root, rp('nope')).toList(),
        throwsA(isA<StorageNotFound>()),
      );
    });

    test('openRead of a folder fails with StorageOtherError', () async {
      await fa.createFolder(root, rp('d'));
      await expectLater(
        fa.openRead(root, rp('d')).toList(),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test('cancelling a read stops it and leaves the file alone', () async {
      await write('f', List<int>.filled(2 * 1024 * 1024, 1));
      await fa.openRead(root, rp('f')).first;
      expect((await fa.stat(root, rp('f')))!.size, 2 * 1024 * 1024);
    });
  });

  group('createFolder', () {
    test('creates one folder', () async {
      await fa.createFolder(root, rp('d'));
      expect((await fa.stat(root, rp('d')))!.type, EntryType.directory);
    });
    test('an existing folder or file is StorageAlreadyExists', () async {
      await fa.createFolder(root, rp('d'));
      await write('f', [1]);
      await expectLater(
        fa.createFolder(root, rp('d')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await expectLater(
        fa.createFolder(root, rp('f')),
        throwsA(isA<StorageAlreadyExists>()),
      );
    });
    test('a missing parent is StorageNotFound', () async {
      await expectLater(
        fa.createFolder(root, rp('a/b')),
        throwsA(isA<StorageNotFound>()),
      );
      expect(await fa.stat(root, rp('a')), isNull);
    });
  });

  group('rename', () {
    test('renames a file in place', () async {
      await write('a', [1, 2]);
      await fa.rename(root, rp('a'), rp('b'));
      expect(await fa.stat(root, rp('a')), isNull);
      expect(await read('b'), [1, 2]);
    });
    test('renames a folder with its contents', () async {
      await fa.createFolder(root, rp('.partial-x'));
      await fa.createFolder(root, rp('.partial-x/sub'));
      await write('.partial-x/sub/f', [5]);
      await fa.rename(root, rp('.partial-x'), rp('x'));
      expect(await fa.stat(root, rp('.partial-x')), isNull);
      expect(await read('x/sub/f'), [5]);
    });
    test('never overwrites a file or a folder', () async {
      await write('a', [1]);
      await write('b', [2]);
      await fa.createFolder(root, rp('d'));
      await fa.createFolder(root, rp('e'));
      await expectLater(
        fa.rename(root, rp('a'), rp('b')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await expectLater(
        fa.rename(root, rp('d'), rp('e')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await expectLater(
        fa.rename(root, rp('a'), rp('d')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect(await read('a'), [1]);
      expect(await read('b'), [2]);
    });
    test('a missing source is StorageNotFound', () async {
      await expectLater(
        fa.rename(root, rp('nope'), rp('x')),
        throwsA(isA<StorageNotFound>()),
      );
    });
    test('a missing destination parent is StorageNotFound', () async {
      await write('a', [1]);
      await expectLater(
        fa.rename(root, rp('a'), rp('nope/b')),
        throwsA(isA<StorageNotFound>()),
      );
      expect(await read('a'), [1]);
    });
    test('a folder cannot move into itself', () async {
      await fa.createFolder(root, rp('a'));
      await fa.createFolder(root, rp('a/sub'));
      await expectLater(
        fa.rename(root, rp('a'), rp('a/sub/b')),
        throwsA(isA<StorageOtherError>()),
      );
      expect(await fa.stat(root, rp('a/sub')), isNotNull);
    });
    test('a sibling whose name starts the same is not "inside"', () async {
      await fa.createFolder(root, rp('a'));
      await fa.rename(root, rp('a'), rp('ab'));
      expect(await fa.stat(root, rp('ab')), isNotNull);
    });
    test('moves a file to another folder with the same name', () async {
      await fa.createFolder(root, rp('d'));
      await write('f', [3]);
      await fa.rename(root, rp('f'), rp('d/f'));
      expect(await read('d/f'), [3]);
      expect(await fa.stat(root, rp('f')), isNull);
    });
  });

  group('delete', () {
    test('deletes a file', () async {
      await write('a', [1]);
      await fa.delete(root, rp('a'));
      expect(await fa.stat(root, rp('a')), isNull);
    });
    test('deletes a folder with everything in it', () async {
      await fa.createFolder(root, rp('d'));
      await fa.createFolder(root, rp('d/e'));
      await write('d/e/f', [1]);
      await write('d/g', [1]);
      await write('keep', [1]);
      await fa.delete(root, rp('d'));
      expect(await fa.stat(root, rp('d')), isNull);
      expect(await fa.stat(root, rp('keep')), isNotNull);
    });
    test('a missing path is StorageNotFound', () async {
      await expectLater(
        fa.delete(root, rp('nope')),
        throwsA(isA<StorageNotFound>()),
      );
    });
    test('the root cannot be deleted', () async {
      await write('a', [1]);
      await expectLater(
        fa.delete(root, RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
      expect(await fa.stat(root, rp('a')), isNotNull);
    });
  });

  group('free space', () {
    test('is null or not negative', () async {
      final int? free = await fa.freeSpace(root);
      if (free != null) expect(free, greaterThanOrEqualTo(0));
    });
  });
}
