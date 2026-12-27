import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/storage_folder_remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/domain/rules/snapshot_naming.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/remote_storage_contract.dart';

/// Forwards to [inner]; tests change behavior by overriding hooks.
class WrappedAccess implements FolderAccess {
  WrappedAccess(this.inner);
  final FolderAccess inner;
  Future<ByteSink> Function(FolderRef, RelPath, bool)? onOpenWrite;
  Future<void> Function(FolderRef, RelPath, RelPath)? onRename;
  final List<String> deleted = <String>[];

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) =>
      inner.walk(root, cancel: cancel);
  @override
  Future<List<FolderEntry>> list(
    FolderRef root,
    RelPath folder, {
    CancelToken? cancel,
  }) => inner.list(root, folder, cancel: cancel);
  @override
  Stream<List<int>> openRead(FolderRef root, RelPath file) =>
      inner.openRead(root, file);
  @override
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  }) => onOpenWrite != null
      ? onOpenWrite!(root, file, overwrite)
      : inner.openWrite(root, file, overwrite: overwrite);
  @override
  Future<void> createFolder(FolderRef root, RelPath path) =>
      inner.createFolder(root, path);
  @override
  Future<void> rename(FolderRef root, RelPath from, RelPath to) =>
      onRename != null
      ? onRename!(root, from, to)
      : inner.rename(root, from, to);
  @override
  Future<void> delete(FolderRef root, RelPath path) {
    deleted.add(path.toString());
    return inner.delete(root, path);
  }

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) =>
      inner.stat(root, path);
  @override
  Future<int?> freeSpace(FolderRef root) => inner.freeSpace(root);
  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) =>
      inner.compare(a, b);
}

Stream<List<int>> chunks(List<int> bytes, [int size = 3]) async* {
  for (int i = 0; i < bytes.length; i += size) {
    yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
  }
}

Future<List<int>> readAll(Stream<List<int>> s) async {
  final BytesBuilder b = BytesBuilder();
  await for (final List<int> c in s) {
    b.add(c);
  }
  return b.takeBytes();
}

RelPath rp(String s) => RelPath(s.split('/'));

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('sfr_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('StorageFolderRemote over LocalFolderAccess follows the contract', () {
    final List<Directory> made = <Directory>[];
    tearDownAll(() {
      for (final Directory d in made) {
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    });
    remoteStorageContract(() {
      final Directory d = Directory.systemTemp.createTempSync('sfr_c_');
      made.add(d);
      return StorageFolderRemote(LocalFolderAccess(), FolderRef(d.path));
    });
  });

  group('StorageFolderRemote over the fake follows the contract', () {
    remoteStorageContract(
      () => StorageFolderRemote(FakeFolderAccess(), const FolderRef('/fake')),
    );
  });

  group('upload', () {
    late WrappedAccess access;
    late StorageFolderRemote remote;
    setUp(() {
      access = WrappedAccess(LocalFolderAccess());
      remote = StorageFolderRemote(access, FolderRef(tmp.path));
    });

    test('too few bytes: StorageOtherError and no partial file', () async {
      await expectLater(
        remote.upload(rp('a'), chunks([1, 2, 3]), length: 5),
        throwsA(isA<StorageOtherError>()),
      );
      expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
    });

    test(
      'too many bytes: StorageOtherError, no partial file, extra not written',
      () async {
        await expectLater(
          remote.upload(rp('a'), chunks([1, 2, 3, 4, 5, 6]), length: 4),
          throwsA(isA<StorageOtherError>()),
        );
        expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
      },
    );

    test('cancel mid-upload: StorageCancelled and no partial file', () async {
      final CancelToken t = CancelToken();
      await expectLater(
        remote.upload(
          rp('a'),
          chunks(List<int>.filled(100, 1), 10),
          length: 100,
          cancel: t,
          onProgress: (int n) {
            if (n >= 30) t.cancel();
          },
        ),
        throwsA(isA<StorageCancelled>()),
      );
      expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
    });

    test(
      'cancel while the source is silent: StorageCancelled, cleaned up',
      () async {
        // The source sends one chunk and then nothing; no chunk or end will
        // come to trigger a check between chunks.
        bool sourceCancelled = false;
        final StreamController<List<int>> src = StreamController<List<int>>(
          onCancel: () => sourceCancelled = true,
        );
        src.add([1, 2, 3]);
        final CancelToken t = CancelToken();
        final Future<void> up = remote.upload(
          rp('a'),
          src.stream,
          length: 100,
          cancel: t,
          onProgress: (_) => Timer(const Duration(milliseconds: 20), t.cancel),
        );
        await expectLater(
          up.timeout(const Duration(seconds: 5)),
          throwsA(isA<StorageCancelled>()),
        );
        expect(sourceCancelled, isTrue);
        expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
      },
    );

    test(
      'a failing source stream: its error comes through, no partial file',
      () async {
        Stream<List<int>> bad() async* {
          yield [1, 2];
          throw const StorageNetworkError('boom');
        }

        await expectLater(
          remote.upload(rp('a'), bad(), length: 10),
          throwsA(isA<StorageNetworkError>()),
        );
        expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
      },
    );

    test('progress is the running total', () async {
      final List<int> seen = <int>[];
      await remote.upload(
        rp('a'),
        chunks(List<int>.filled(10, 1), 4),
        length: 10,
        onProgress: seen.add,
      );
      expect(seen, [4, 8, 10]);
    });

    test(
      'a write error from the sink surfaces and the file is removed',
      () async {
        access.onOpenWrite = (root, file, overwrite) async {
          final ByteSink real = await access.inner.openWrite(
            root,
            file,
            overwrite: overwrite,
          );
          return _FailingSink(real, failAfterBytes: 4);
        };
        await expectLater(
          remote.upload(
            rp('a'),
            chunks(List<int>.filled(20, 1), 4),
            length: 20,
          ),
          throwsA(
            isA<StorageOtherError>().having(
              (e) => e.message,
              'message',
              contains('drive is full'),
            ),
          ),
        );
        expect(File(p.join(tmp.path, 'a')).existsSync(), isFalse);
      },
    );

    test('a pre-existing file is replaced', () async {
      File(p.join(tmp.path, 'a')).writeAsBytesSync([9, 9, 9, 9, 9]);
      await remote.upload(rp('a'), chunks([1, 2]), length: 2);
      expect(File(p.join(tmp.path, 'a')).readAsBytesSync(), [1, 2]);
    });

    test('a large upload stays streaming: 32 MiB in 1 MiB chunks', () async {
      Stream<List<int>> big() async* {
        for (int i = 0; i < 32; i++) {
          yield Uint8List(1024 * 1024);
        }
      }

      await remote.upload(rp('big'), big(), length: 32 * 1024 * 1024);
      expect(File(p.join(tmp.path, 'big')).lengthSync(), 32 * 1024 * 1024);
    });
  });

  group('the .partial- step (R4.3)', () {
    test('a snapshot folder is published by renaming in place', () async {
      final StorageFolderRemote r = StorageFolderRemote(
        LocalFolderAccess(),
        FolderRef(tmp.path),
      );
      final SnapshotName name = SnapshotName(
        DateTime.utc(2025, 1, 15, 8),
        'laptop',
      );
      final RelPath game = rp('hades');
      await r.createFolder(game);
      final RelPath partial = game.child(PartialSnapshot.folderNameFor(name));
      await r.createFolder(partial);
      await r.createFolder(partial.child('sub'));
      await r.upload(
        partial.child('sub').child('s.sav'),
        chunks([1, 2, 3]),
        length: 3,
      );
      await r.rename(partial, game.child(name.folderName));

      final List<RemoteEntry> l = await r.list(game);
      expect(l.map((e) => e.name), [name.folderName]);
      expect(SnapshotName.tryParse(l.single.name), isNotNull);
      expect(
        await readAll(
          r.download(game.child(name.folderName).child('sub').child('s.sav')),
        ),
        [1, 2, 3],
      );
    });

    test('a snapshot that exists already is not replaced (R4.7)', () async {
      final StorageFolderRemote r = StorageFolderRemote(
        LocalFolderAccess(),
        FolderRef(tmp.path),
      );
      await r.createFolder(rp('g'));
      await r.createFolder(rp('g/.partial-x'));
      await r.createFolder(rp('g/x'));
      await r.upload(rp('g/x/keep'), chunks([7]), length: 1);
      await expectLater(
        r.rename(rp('g/.partial-x'), rp('g/x')),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect(await readAll(r.download(rp('g/x/keep'))), [7]);
    });
  });

  group('download', () {
    test('cancel stops the stream', () async {
      final StorageFolderRemote r = StorageFolderRemote(
        LocalFolderAccess(),
        FolderRef(tmp.path),
      );
      await r.upload(
        rp('a'),
        Stream.value(List<int>.filled(2 * 1024 * 1024, 1)),
        length: 2 * 1024 * 1024,
      );
      final CancelToken t = CancelToken();
      int got = 0;
      await expectLater(() async {
        await for (final List<int> c in r.download(
          rp('a'),
          cancel: t,
          onProgress: (n) => t.cancel(),
        )) {
          got += c.length;
        }
      }(), throwsA(isA<StorageCancelled>()));
      expect(got, greaterThan(0));
      expect(got, lessThan(2 * 1024 * 1024));
    });
  });

  test('download: a cancel on the last chunk still cancels', () async {
    final StorageFolderRemote r = StorageFolderRemote(
      LocalFolderAccess(),
      FolderRef(tmp.path),
    );
    await r.upload(rp('one'), Stream.value([9]), length: 1);
    final CancelToken t = CancelToken();
    await expectLater(
      r.download(rp('one'), cancel: t, onProgress: (_) => t.cancel()).toList(),
      throwsA(isA<StorageCancelled>()),
    );
  });

  group('list and stat', () {
    test('list gives names, types and sizes', () async {
      final StorageFolderRemote r = StorageFolderRemote(
        LocalFolderAccess(),
        FolderRef(tmp.path),
      );
      await r.createFolder(rp('d'));
      await r.upload(rp('f'), chunks([1, 2]), length: 2);
      final Map<String, RemoteEntry> by = {
        for (final RemoteEntry e in await r.list(RelPath.root)) e.name: e,
      };
      expect(by['d']!.type, EntryType.directory);
      expect(by['d']!.size, isNull);
      expect(by['f']!.size, 2);
      expect(by['f']!.modified, isNull);
    });

    test(
      'lost access is passed on, so the UI can ask for the folder again',
      () async {
        final FakeFolderAccess fake = FakeFolderAccess()
          ..lostAccess.add('/fake');
        final StorageFolderRemote r = StorageFolderRemote(
          fake,
          const FolderRef('/fake'),
        );
        await expectLater(
          r.list(RelPath.root),
          throwsA(isA<StorageAccessLost>()),
        );
        await expectLater(
          r.stat(RelPath.root),
          throwsA(isA<StorageAccessLost>()),
        );
      },
    );
  });
}

class _FailingSink implements ByteSink {
  _FailingSink(this._inner, {required this.failAfterBytes});
  final ByteSink _inner;
  final int failAfterBytes;
  int _seen = 0;

  @override
  void add(List<int> data) {
    _seen += data.length;
    if (_seen <= failAfterBytes) _inner.add(data);
  }

  @override
  Future<void> flush() async {
    if (_seen > failAfterBytes) {
      throw const StorageOtherError(
        'The drive is full. Free some space and try again.',
      );
    }
    await _inner.flush();
  }

  @override
  Future<void> close() => _inner.close();
}
