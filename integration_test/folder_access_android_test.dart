// Runs the shared FolderAccess contract on an Android emulator or device,
// through the real platform channel and the Kotlin code, against the debug-only
// test documents provider. Run with:
//
//   flutter test integration_test/folder_access_android_test.dart -d <device>
//
// The real system picker and the external storage provider are covered by
// `android/app/src/androidTest` (see design section 10.2).
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:save_sync/adapters/android_folder_access.dart';
import 'package:save_sync/adapters/android_folder_picker.dart';
import 'package:save_sync/adapters/storage_folder_remote.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../test/fakes/folder_access_contract.dart';
import '../test/fakes/remote_storage_contract.dart';

const String authority = 'dev.hectorzelaya.save_sync.testdocs';

String newTree([String prefix = 't']) {
  final String id = Random.secure().nextInt(1 << 30).toRadixString(16);
  return 'content://$authority/tree/$prefix$id';
}

RelPath rp(String s) => RelPath(s.split('/'));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('AndroidFolderAccess follows the FolderAccess contract', () {
    folderAccessContract(
      () async => (AndroidFolderAccess(), FolderRef(newTree())),
    );
  });

  group(
    'StorageFolderRemote on a SAF tree follows the RemoteStorage contract',
    () {
      remoteStorageContract(
        () => StorageFolderRemote(AndroidFolderAccess(), FolderRef(newTree())),
      );
    },
  );

  group('lost access reaches Dart as StorageAccessLost', () {
    final AndroidFolderAccess fa = AndroidFolderAccess();

    test('a revoked grant is "permission"', () async {
      final FolderRef r = FolderRef(newTree('revoked-'));
      for (final Future<Object?> Function() op in <Future<Object?> Function()>[
        () => fa.stat(r, RelPath.root),
        () => fa.list(r, RelPath.root),
        () => fa.walk(r).toList(),
        () => fa.openRead(r, rp('a')).toList(),
        () => fa.openWrite(r, rp('a')),
        () => fa.createFolder(r, rp('a')),
        () => fa.delete(r, rp('a')),
        () => fa.freeSpace(r),
      ]) {
        await expectLater(
          op(),
          throwsA(
            isA<StorageAccessLost>().having(
              (e) => e.reason,
              'reason',
              AccessLostReason.permission,
            ),
          ),
        );
      }
    });

    test('an unplugged drive is "unavailable"', () async {
      final FolderRef r = FolderRef(newTree('unplugged-'));
      await expectLater(
        fa.list(r, RelPath.root),
        throwsA(
          isA<StorageAccessLost>().having(
            (e) => e.reason,
            'reason',
            AccessLostReason.unavailable,
          ),
        ),
      );
    });

    test('messages hold no URI', () async {
      final FolderRef r = FolderRef(newTree('revoked-'));
      try {
        await fa.stat(r, RelPath.root);
        fail('should throw');
      } on StorageException catch (e) {
        expect(e.message, isNot(contains('content:')));
        expect(e.message, contains('Pick the folder again'));
      }
    });

    test('a locator that is not a tree URI is refused', () async {
      await expectLater(
        fa.stat(const FolderRef('file:///sdcard/x'), RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
    });
  });

  group('Android specifics', () {
    test('free space comes from the provider', () async {
      final AndroidFolderAccess fa = AndroidFolderAccess();
      expect(await fa.freeSpace(FolderRef(newTree())), 123456789);
    });

    test('a 48 MiB file streams in chunks of at most 1 MiB', () async {
      final AndroidFolderAccess fa = AndroidFolderAccess();
      final FolderRef r = FolderRef(newTree());
      final ByteSink s = await fa.openWrite(r, rp('big'));
      final Uint8List block = Uint8List(1024 * 1024);
      for (int i = 0; i < 48; i++) {
        block[0] = i;
        s.add(Uint8List.fromList(block));
        await s.flush();
      }
      await s.close();
      expect((await fa.stat(r, rp('big')))!.size, 48 * 1024 * 1024);
      int total = 0;
      int biggest = 0;
      int firsts = 0;
      await for (final List<int> c in fa.openRead(r, rp('big'))) {
        total += c.length;
        if (c.length > biggest) biggest = c.length;
        if (total == c.length) firsts = c[0];
      }
      expect(total, 48 * 1024 * 1024);
      expect(biggest, lessThanOrEqualTo(1024 * 1024));
      expect(firsts, 0);
    });

    test('a folder cannot be moved and renamed in one call', () async {
      final AndroidFolderAccess fa = AndroidFolderAccess();
      final FolderRef r = FolderRef(newTree());
      await fa.createFolder(r, rp('d'));
      final ByteSink s = await fa.openWrite(r, rp('f'));
      s.add([1]);
      await s.close();
      await expectLater(
        fa.rename(r, rp('f'), rp('d/g')),
        throwsA(isA<StorageOtherError>()),
      );
      expect(await fa.stat(r, rp('f')), isNotNull);
    });

    test('compare uses tree URIs without calling the provider', () async {
      final AndroidFolderAccess fa = AndroidFolderAccess();
      expect(
        await fa.compare(
          FolderRef('content://$authority/tree/a'),
          FolderRef('content://$authority/tree/a'),
        ),
        FolderRelation.same,
      );
      expect(
        await fa.compare(
          FolderRef('content://$authority/tree/a'),
          FolderRef('content://$authority/tree/b'),
        ),
        FolderRelation.unknown,
      );
    });
  });

  group('test connection on a SAF tree', () {
    test('passes on a working folder', () async {
      final StorageFolderRemote remote = StorageFolderRemote(
        AndroidFolderAccess(),
        FolderRef(newTree()),
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.ok, isTrue, reason: '${r.firstError}');
      expect(await remote.list(RelPath.root), isEmpty);
    });

    test('reports lost access as its own kind', () async {
      final StorageFolderRemote remote = StorageFolderRemote(
        AndroidFolderAccess(),
        FolderRef(newTree('revoked-')),
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.accessLost, isTrue);
    });
  });

  group('AndroidFolderPicker', () {
    test('typed paths are not supported and release is harmless', () async {
      final AndroidFolderPicker picker = AndroidFolderPicker();
      expect(picker.supportsTypedPath, isFalse);
      await picker.release(FolderRef(newTree()));
    });
  });
}
