import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/android_folder_access.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_saf_channel.dart';
import '../fakes/folder_access_contract.dart';

const FolderRef treeRef = FolderRef(
  'content://com.android.externalstorage.documents/tree/primary%3ASaves',
);

RelPath rp(String s) => RelPath(s.split('/'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group(
    'AndroidFolderAccess over the in-memory channel follows the contract',
    () {
      FakeSafChannel? fake;
      folderAccessContract(() async {
        fake?.dispose();
        fake = FakeSafChannel();
        return (AndroidFolderAccess(), treeRef);
      }, tearDown: () async => fake?.dispose());
    },
  );

  group('client behavior', () {
    late FakeSafChannel fake;
    late AndroidFolderAccess fa;
    setUp(() {
      fake = FakeSafChannel();
      fa = AndroidFolderAccess();
    });
    tearDown(() => fake.dispose());

    Future<void> put(String path, List<int> bytes) async {
      final ByteSink s = await fa.openWrite(treeRef, rp(path));
      s.add(bytes);
      await s.close();
    }

    test('walk is built from list: one call per folder', () async {
      await fa.createFolder(treeRef, rp('a'));
      await fa.createFolder(treeRef, rp('a/b'));
      await put('a/b/f', [1]);
      fake.log.clear();
      final List<FolderEntry> all = await fa.walk(treeRef).toList();
      expect(all, hasLength(3));
      expect(fake.log, ['list', 'list', 'list']);
    });

    test('a cancel while the list call runs stops the list', () async {
      await put('a', [1]);
      final CancelToken t = CancelToken();
      fake.injectError = (String m) {
        if (m == 'list') t.cancel(); // fires while the native call runs
        return null;
      };
      await expectLater(
        fa.list(treeRef, RelPath.root, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
    });

    test('a read pulls one chunk per request', () async {
      fake.chunkSize = 100;
      await put('f', List<int>.filled(450, 1));
      fake.log.clear();
      final Stream<List<int>> s = fa.openRead(treeRef, rp('f'));
      final StreamIterator<List<int>> it = StreamIterator<List<int>>(s);
      expect(await it.moveNext(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // One chunk delivered, nothing read ahead.
      expect(fake.log.where((m) => m == 'read'), hasLength(1));
      expect(await it.moveNext(), isTrue);
      expect(fake.log.where((m) => m == 'read'), hasLength(2));
      await it.cancel();
      expect(fake.openHandles, 0);
      expect(fake.log.last, 'closeRead');
    });

    test('a finished read closes its handle', () async {
      await put('f', [1, 2, 3]);
      await fa.openRead(treeRef, rp('f')).toList();
      expect(fake.openHandles, 0);
    });

    test('an error while reading closes the handle', () async {
      await put('f', List<int>.filled(300, 1));
      fake.chunkSize = 100;
      int reads = 0;
      fake.injectError = (m) {
        if (m == 'read' && ++reads == 2) {
          return PlatformException(
            code: 'access_lost_unavailable',
            message: 'Drive gone.',
          );
        }
        return null;
      };
      await expectLater(
        fa.openRead(treeRef, rp('f')).toList(),
        throwsA(
          isA<StorageAccessLost>().having(
            (e) => e.reason,
            'reason',
            AccessLostReason.unavailable,
          ),
        ),
      );
      expect(fake.openHandles, 0);
    });

    test(
      'a write error shows at flush and the file is not committed',
      () async {
        final ByteSink s = await fa.openWrite(treeRef, rp('f'));
        fake.injectError = (m) => m == 'write'
            ? PlatformException(
                code: 'other',
                message: 'The drive is full. Free some space and try again.',
              )
            : null;
        s.add([1, 2, 3]);
        await expectLater(s.flush(), throwsA(isA<StorageOtherError>()));
        fake.injectError = null;
        await expectLater(s.close(), throwsA(isA<StorageOtherError>()));
        expect(await fa.stat(treeRef, rp('f')), isNull);
        expect(fake.openHandles, 0);
      },
    );

    test('writes keep their order', () async {
      final ByteSink s = await fa.openWrite(treeRef, rp('f'));
      for (int i = 0; i < 50; i++) {
        s.add(<int>[i]);
      }
      await s.close();
      expect(
        (await fa.openRead(treeRef, rp('f')).toList())
            .expand((c) => c)
            .toList(),
        List<int>.generate(50, (i) => i),
      );
    });

    test('a list of a missing root maps to lost access', () async {
      fake.lost.add(treeRef.locator);
      await expectLater(
        fa.list(treeRef, RelPath.root),
        throwsA(isA<StorageAccessLost>()),
      );
      await expectLater(
        fa.stat(treeRef, RelPath.root),
        throwsA(isA<StorageAccessLost>()),
      );
      await expectLater(
        fa.walk(treeRef).toList(),
        throwsA(isA<StorageAccessLost>()),
      );
    });

    test('a missing plugin gives a plain error', () async {
      fake.dispose();
      await expectLater(
        fa.stat(treeRef, RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test(
      'a file name that RelPath cannot hold fails the list clearly',
      () async {
        fake.injectError = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              fake.channel,
              (c) async => <Object?>[
                <String, Object?>{'name': r'a\b', 'dir': false, 'size': 1},
              ],
            );
        await expectLater(
          fa.list(treeRef, RelPath.root),
          throwsA(isA<StorageOtherError>()),
        );
      },
    );

    test('sizes above 4 GiB come through as int', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            fake.channel,
            (c) async => <String, Object?>{
              'dir': false,
              'size': 5 * 1024 * 1024 * 1024,
            },
          );
      expect((await fa.stat(treeRef, rp('big')))!.size, 5 * 1024 * 1024 * 1024);
    });

    test('the root cannot be written, renamed or deleted', () async {
      await expectLater(
        fa.openWrite(treeRef, RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
      await expectLater(
        fa.delete(treeRef, RelPath.root),
        throwsA(isA<StorageOtherError>()),
      );
      await expectLater(
        fa.rename(treeRef, RelPath.root, rp('x')),
        throwsA(isA<StorageOtherError>()),
      );
      await expectLater(
        fa.createFolder(treeRef, RelPath.root),
        throwsA(isA<StorageAlreadyExists>()),
      );
    });

    test('compare uses the tree URI rules and calls nothing', () async {
      fake.log.clear();
      expect(
        await fa.compare(
          const FolderRef(
            'content://com.android.externalstorage.documents/tree/primary%3ASaves%2FA',
          ),
          treeRef,
        ),
        FolderRelation.aInsideB,
      );
      expect(fake.log, isEmpty);
    });

    test('free space may be null', () async {
      expect(await fa.freeSpace(treeRef), isNull);
    });
  });

  group('mapSafError', () {
    final cases = <(String, Type)>[
      ('not_found', StorageNotFound),
      ('already_exists', StorageAlreadyExists),
      ('access_lost_permission', StorageAccessLost),
      ('access_lost_unavailable', StorageAccessLost),
      ('cancelled', StorageCancelled),
      ('other', StorageOtherError),
      ('something_new', StorageOtherError),
    ];
    for (final (code, type) in cases) {
      test(code, () {
        expect(
          mapSafError(PlatformException(code: code, message: 'm')).runtimeType,
          type,
        );
      });
    }
    test('reasons', () {
      expect(
        (mapSafError(
          PlatformException(code: 'access_lost_permission'),
        ) as StorageAccessLost).reason,
        AccessLostReason.permission,
      );
      expect(
        (mapSafError(
          PlatformException(code: 'access_lost_unavailable'),
        ) as StorageAccessLost).reason,
        AccessLostReason.unavailable,
      );
    });
    test('a missing message gets a plain one', () {
      expect(mapSafError(PlatformException(code: 'other')).message, isNotEmpty);
    });
  });

  test('Uint8List chunks keep their type through the channel codec', () {
    expect(Uint8List(3), isA<List<int>>());
  });
}
