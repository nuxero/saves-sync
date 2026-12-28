import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

/// Rules every [RemoteStorage] must follow. Specs `folder-access` and
/// `webdav-remote` run this against their implementations.
void remoteStorageContract(FutureOr<RemoteStorage> Function() make) {
  late RemoteStorage s;
  setUp(() async => s = await make());

  Stream<List<int>> chunks(List<int> bytes, [int size = 3]) async* {
    for (int i = 0; i < bytes.length; i += size) {
      yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
    }
  }

  Future<List<int>> readAll(Stream<List<int>> st) async {
    final BytesBuilder b = BytesBuilder();
    await for (final List<int> c in st) {
      b.add(c);
    }
    return b.takeBytes();
  }

  Future<void> put(RelPath p, List<int> bytes) =>
      s.upload(p, chunks(bytes), length: bytes.length);

  final RelPath game = RelPath(['game']);
  final RelPath file = game.child('a.sav');

  group('list and stat', () {
    test('root of an empty remote is empty', () async {
      expect(await s.list(RelPath.root), isEmpty);
    });
    test('list of a missing folder throws StorageNotFound', () async {
      await expectLater(s.list(game), throwsA(isA<StorageNotFound>()));
    });
    test('stat of a missing path is null', () async {
      expect(await s.stat(game), isNull);
    });
    test('list shows files with size and folders without', () async {
      await s.createFolder(game);
      await s.createFolder(game.child('sub'));
      await put(file, [1, 2, 3, 4, 5]);
      final List<RemoteEntry> l = await s.list(game);
      final Map<String, RemoteEntry> byName = {for (final e in l) e.name: e};
      expect(byName.keys.toSet(), {'sub', 'a.sav'});
      expect(byName['sub']!.type, EntryType.directory);
      expect(byName['a.sav']!.type, EntryType.file);
      // Size may be unknown (null), but it must not be wrong.
      expect(byName['a.sav']!.size, anyOf(isNull, 5));
    });
    test('stat reports type and size', () async {
      await s.createFolder(game);
      await put(file, [1, 2]);
      expect((await s.stat(game))!.type, EntryType.directory);
      final RemoteEntry f = (await s.stat(file))!;
      expect(f.type, EntryType.file);
      expect(f.size, anyOf(isNull, 2));
    });
  });

  group('createFolder', () {
    test('creates a folder', () async {
      await s.createFolder(game);
      expect(await s.stat(game), isNotNull);
    });
    test('existing folder throws StorageAlreadyExists', () async {
      await s.createFolder(game);
      await expectLater(
        s.createFolder(game),
        throwsA(isA<StorageAlreadyExists>()),
      );
    });
    test('missing parent throws StorageNotFound', () async {
      await expectLater(
        s.createFolder(game.child('x')),
        throwsA(isA<StorageNotFound>()),
      );
    });
  });

  group('upload and download', () {
    final bytes = List<int>.generate(1000, (i) => i % 251);

    test('round trip with progress', () async {
      await s.createFolder(game);
      final List<int> up = <int>[];
      await s.upload(
        file,
        chunks(bytes, 64),
        length: bytes.length,
        onProgress: up.add,
      );
      expect(up.last, bytes.length);
      expect(up, orderedEquals([...up]..sort()));

      final List<int> down = <int>[];
      expect(await readAll(s.download(file, onProgress: down.add)), bytes);
      expect(down.last, bytes.length);
    });
    test('empty file', () async {
      await s.createFolder(game);
      await put(file, []);
      expect(await readAll(s.download(file)), isEmpty);
      expect((await s.stat(file))!.size, anyOf(isNull, 0));
    });
    test('upload replaces an existing file', () async {
      await s.createFolder(game);
      await put(file, [1, 2, 3]);
      await put(file, [9]);
      expect(await readAll(s.download(file)), [9]);
    });
    test('wrong length throws StorageOtherError', () async {
      await s.createFolder(game);
      await expectLater(
        s.upload(file, chunks([1, 2, 3]), length: 5),
        throwsA(isA<StorageOtherError>()),
      );
    });
    test('upload into a missing folder throws StorageNotFound', () async {
      await expectLater(put(file, [1]), throwsA(isA<StorageNotFound>()));
    });
    test('download of a missing file fails through the stream with StorageNotFound', () async {
      await expectLater(
        readAll(s.download(file)),
        throwsA(isA<StorageNotFound>()),
      );
    });
  });

  group('rename', () {
    test('renames a folder with its content', () async {
      await s.createFolder(game);
      await put(file, [1, 2]);
      final RelPath to = RelPath(['done']);
      await s.rename(game, to);
      expect(await s.stat(game), isNull);
      expect(await readAll(s.download(to.child('a.sav'))), [1, 2]);
    });
    test(
      'never overwrites: existing destination throws StorageAlreadyExists',
      () async {
        await s.createFolder(game);
        await s.createFolder(RelPath(['other']));
        await put(file, [1]);
        await expectLater(
          s.rename(game, RelPath(['other'])),
          throwsA(isA<StorageAlreadyExists>()),
        );
        expect(await readAll(s.download(file)), [1]);
      },
    );
    test('missing source throws StorageNotFound', () async {
      await expectLater(
        s.rename(game, RelPath(['x'])),
        throwsA(isA<StorageNotFound>()),
      );
    });
  });

  group('delete', () {
    test('deletes a folder recursively', () async {
      await s.createFolder(game);
      await s.createFolder(game.child('sub'));
      await put(game.child('sub').child('f'), [1]);
      await s.delete(game);
      expect(await s.stat(game), isNull);
    });
    test('missing path throws StorageNotFound', () async {
      await expectLater(s.delete(game), throwsA(isA<StorageNotFound>()));
    });
  });

  group('cancellation', () {
    test('a cancelled token makes each call throw StorageCancelled', () async {
      await s.createFolder(game);
      await put(file, [1, 2, 3]);
      final CancelToken t = CancelToken()..cancel();
      await expectLater(
        s.list(game, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        s.stat(game, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        s.createFolder(game.child('x'), cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        s.delete(file, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        s.rename(file, game.child('b'), cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        s.upload(game.child('c'), chunks([1]), length: 1, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      await expectLater(
        readAll(s.download(file, cancel: t)),
        throwsA(isA<StorageCancelled>()),
      );
      expect(await s.stat(file), isNotNull);
    });
    test('cancelling during an upload stops it and leaves no file', () async {
      await s.createFolder(game);
      final CancelToken t = CancelToken();
      Stream<List<int>> slow() async* {
        yield [1, 2, 3];
        t.cancel();
        yield [4, 5, 6];
      }

      await expectLater(
        s.upload(file, slow(), length: 6, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      expect(await s.stat(file), isNull);
    });
  });
}
