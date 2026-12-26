import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/secret_store.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/fake_secret_store.dart';
import '../fakes/remote_storage_contract.dart';

void main() {
  group('RelPath', () {
    final bad = <(String, String)>[
      ('empty', ''),
      ('dot', '.'),
      ('dot dot', '..'),
      ('slash inside', 'a/b'),
      ('leading slash', '/a'),
      ('backslash', r'a\b'),
      ('NUL', 'a\u0000b'),
    ];
    for (final (desc, seg) in bad) {
      test(
        'rejects $desc',
        () => expect(() => RelPath([seg]), throwsArgumentError),
      );
      test(
        'child rejects $desc',
        () => expect(() => RelPath.root.child(seg), throwsArgumentError),
      );
    }
    test('accepts unicode, spaces, leading dots and dashes', () {
      expect(
        RelPath(['ハデス', 'a b', '.partial-x', '-', '...']).segments,
        hasLength(5),
      );
    });
    test('navigation', () {
      final p = RelPath(['a', 'b']);
      expect(p.name, 'b');
      expect(p.parent, RelPath(['a']));
      expect(p.parent!.parent, RelPath.root);
      expect(RelPath.root.parent, isNull);
      expect(RelPath.root.isRoot, isTrue);
      expect(p.toString(), 'a/b');
      expect(p.child('c').segments, ['a', 'b', 'c']);
    });
    test('equality and hash', () {
      expect(RelPath(['a', 'b']), RelPath(['a', 'b']));
      expect(RelPath(['a', 'b']).hashCode, RelPath(['a', 'b']).hashCode);
      expect(RelPath(['a']) == RelPath(['b']), isFalse);
      expect(RelPath(['a']) == RelPath(['a', 'b']), isFalse);
    });
    test('segments are unmodifiable', () {
      expect(() => RelPath(['a']).segments.add('b'), throwsUnsupportedError);
    });
  });

  group('CancelToken', () {
    test(
      'starts not cancelled, cancel is idempotent and completes the future',
      () async {
        final t = CancelToken();
        expect(t.isCancelled, isFalse);
        t.throwIfCancelled();
        t.cancel();
        t.cancel();
        expect(t.isCancelled, isTrue);
        await t.whenCancelled;
        expect(t.throwIfCancelled, throwsA(isA<StorageCancelled>()));
      },
    );
  });

  group('StorageException', () {
    test('exposes a message and prints the type', () {
      const e = StorageNotFound('Gone');
      expect(e.message, 'Gone');
      expect(e.toString(), contains('StorageNotFound'));
    });
  });

  group('FakeRemoteStorage follows the RemoteStorage contract', () {
    remoteStorageContract(FakeRemoteStorage.new);
  });

  group('FakeFolderAccess', () {
    const root = FolderRef('/target');
    late FakeFolderAccess fa;
    setUp(() => fa = FakeFolderAccess());

    Future<void> write(RelPath p, List<int> b, {bool overwrite = false}) async {
      final sink = await fa.openWrite(root, p, overwrite: overwrite);
      sink.add(b);
      await sink.close();
    }

    test('write, walk, read, stat', () async {
      await fa.createFolder(root, RelPath(['sub']));
      await write(RelPath(['sub', 'a']), [1, 2, 3]);
      await write(RelPath(['b']), [4]);
      final entries = await fa.walk(root).toList();
      expect(entries.map((e) => e.path.toString()).toSet(), {
        'sub',
        'sub/a',
        'b',
      });
      expect(entries.firstWhere((e) => e.path.toString() == 'sub/a').size, 3);
      final read = BytesBuilder();
      await for (final c in fa.openRead(root, RelPath(['sub', 'a']))) {
        read.add(c);
      }
      expect(read.takeBytes(), [1, 2, 3]);
      expect((await fa.stat(root, RelPath(['b'])))!.type, EntryType.file);
      expect(await fa.stat(root, RelPath(['zzz'])), isNull);
    });
    test('openWrite refuses to overwrite unless asked', () async {
      await write(RelPath(['a']), [1]);
      await expectLater(
        fa.openWrite(root, RelPath(['a'])),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await write(RelPath(['a']), [2], overwrite: true);
    });
    test('rename never overwrites, delete is recursive', () async {
      await fa.createFolder(root, RelPath(['d']));
      await write(RelPath(['d', 'f']), [1]);
      await write(RelPath(['x']), [1]);
      await expectLater(
        fa.rename(root, RelPath(['d']), RelPath(['x'])),
        throwsA(isA<StorageAlreadyExists>()),
      );
      await fa.delete(root, RelPath(['d']));
      expect(await fa.stat(root, RelPath(['d'])), isNull);
    });
    test('lost access is a distinct error', () async {
      fa.lostAccess.add(root.locator);
      await expectLater(
        fa.walk(root).toList(),
        throwsA(isA<StorageAccessLost>()),
      );
      await expectLater(fa.freeSpace(root), throwsA(isA<StorageAccessLost>()));
    });
    test('free space may be unknown', () async {
      expect(await fa.freeSpace(root), isNull);
      fa.free = 123;
      expect(await fa.freeSpace(root), 123);
    });
    test('walk honours cancellation', () async {
      await write(RelPath(['a']), [1]);
      final t = CancelToken()..cancel();
      await expectLater(
        fa.walk(root, cancel: t).toList(),
        throwsA(isA<StorageCancelled>()),
      );
    });
    test('FolderRef and FolderEntry have value equality', () {
      expect(const FolderRef('a'), const FolderRef('a'));
      expect(
        FolderEntry(path: RelPath(['a']), type: EntryType.file, size: 1),
        FolderEntry(path: RelPath(['a']), type: EntryType.file, size: 1),
      );
    });
  });

  group('FakeSecretStore', () {
    test('write, read, overwrite, delete, delete when absent', () async {
      final s = FakeSecretStore();
      expect(await s.readPassword('r'), isNull);
      await s.writePassword('r', 'one');
      await s.writePassword('r', 'two');
      expect(await s.readPassword('r'), 'two');
      await s.deletePassword('r');
      await s.deletePassword('r');
      expect(await s.readPassword('r'), isNull);
    });
    test('exposes its backend', () {
      expect(FakeSecretStore().backend, SecretBackend.encryptedFile);
    });
  });
}
