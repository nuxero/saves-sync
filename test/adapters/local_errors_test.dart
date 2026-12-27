import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/local_errors.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

FileSystemException fse(int code) =>
    FileSystemException('x', '/secret/path/file', OSError('os', code));

void main() {
  late Directory good;
  late String gone;
  setUp(() {
    good = Directory.systemTemp.createTempSync('errs_');
    gone = '${good.path}/gone';
  });
  tearDown(() => good.deleteSync(recursive: true));

  Future<StorageException> map(int code, String root) => mapFileSystemException(
    fse(code),
    root: root,
    rel: RelPath(['a', 'b']),
    action: 'read',
  );

  group('with a reachable root', () {
    final cases = <(String, int, Type, String)>[
      ('ENOENT', enoent, StorageNotFound, 'Not found'),
      ('EEXIST', eexist, StorageAlreadyExists, 'already exists'),
      ('ENOTEMPTY', enotempty, StorageAlreadyExists, 'already exists'),
      ('EACCES', eacces, StorageOtherError, 'No permission'),
      ('EPERM', eperm, StorageOtherError, 'No permission'),
      ('ENOTDIR', enotdir, StorageOtherError, 'not a folder'),
      ('EISDIR', eisdir, StorageOtherError, 'is a folder'),
      ('ENOSPC', enospc, StorageOtherError, 'full'),
      ('EROFS', erofs, StorageOtherError, 'read-only'),
      ('EXDEV', exdev, StorageOtherError, 'another drive'),
      ('EIO', eio, StorageOtherError, 'Could not read'),
      ('unknown', 9999, StorageOtherError, 'Could not read'),
    ];
    for (final (desc, code, type, text) in cases) {
      test(desc, () async {
        final StorageException e = await map(code, good.path);
        expect(e.runtimeType, type);
        expect(e.message, contains(text));
        if (code != enospc && code != erofs) {
          expect(e.message, contains('"a/b"'));
        }
        expect(e.message, isNot(contains('/secret/path')));
        expect(e.message, isNot(contains(good.path)));
      });
    }
  });

  group('with an unreachable root', () {
    for (final (String desc, int code) in <(String, int)>[
      ('ENOENT', enoent),
      ('EIO', eio),
      ('ENODEV', enodev),
      ('ENXIO', enxio),
      ('ESTALE', estale),
      ('EACCES', eacces),
      ('ENOTDIR', enotdir),
    ]) {
      test('$desc is access lost', () async {
        final StorageException e = await map(code, gone);
        expect(e, isA<StorageAccessLost>());
        expect(e.message, isNot(contains(gone)));
      });
    }
    test('already exists stays already exists', () async {
      expect(await map(eexist, gone), isA<StorageAlreadyExists>());
    });
  });

  test(
    'a missing root is "unavailable", an unreadable one "permission"',
    () async {
      expect(await rootProblem(gone), AccessLostReason.unavailable);
      expect(await rootProblem(good.path), isNull);
      final File f = File('${good.path}/f')..writeAsStringSync('x');
      expect(await rootProblem(f.path), AccessLostReason.unavailable);
      expect(
        await rootProblem('${f.path}/below'),
        AccessLostReason.unavailable,
      );
      final Link l = Link('${good.path}/l')..createSync(good.path);
      expect(await rootProblem(l.path), isNull, reason: 'a linked root works');
    },
  );

  test(
    'an existing root behind a folder without access is "permission"',
    () async {
      if (Process.runSync('id', <String>['-u']).stdout.toString().trim() ==
          '0') {
        markTestSkipped('root ignores file permissions');
        return;
      }
      final Directory inner = Directory('${good.path}/outer/inner')
        ..createSync(recursive: true);
      Process.runSync('chmod', <String>['000', '${good.path}/outer']);
      try {
        expect(await rootProblem(inner.path), AccessLostReason.permission);
      } finally {
        Process.runSync('chmod', <String>['755', '${good.path}/outer']);
      }
    },
  );

  test('the messages tell the user what to do', () {
    expect(
      accessLost(AccessLostReason.permission).message,
      contains('Pick the folder again'),
    );
    expect(
      accessLost(AccessLostReason.unavailable).message,
      contains('Connect the drive'),
    );
    expect(
      accessLost(AccessLostReason.unavailable).reason,
      AccessLostReason.unavailable,
    );
  });
}
