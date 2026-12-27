import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/storage_folder_remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';

/// Forwards to [inner]. [fail] decides which calls throw.
class FailingRemote implements RemoteStorage {
  FailingRemote(this.inner, this.fail);
  final RemoteStorage inner;
  final StorageException? Function(String op, RelPath path) fail;
  final List<String> calls = <String>[];

  T _check<T>(String op, RelPath path, T Function() run) {
    calls.add('$op ${path.isRoot ? '' : path}');
    final StorageException? e = fail(op, path);
    if (e != null) throw e;
    return run();
  }

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async =>
      _check('list', path, () => inner.list(path, cancel: cancel));
  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) async =>
      _check('createFolder', path, () => inner.createFolder(path));
  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async =>
      _check('upload', path, () => inner.upload(path, data, length: length));
  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => inner.download(path);
  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) async =>
      _check('rename', from, () => inner.rename(from, to));
  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) async =>
      _check('delete', path, () => inner.delete(path));
  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) async =>
      _check('stat', path, () => inner.stat(path));
}

void main() {
  group('testRemoteStorage', () {
    test('passes on a working remote and leaves nothing behind', () async {
      final FakeRemoteStorage remote = FakeRemoteStorage();
      final ConnectionTestResult r = await testRemoteStorage(
        remote,
        random: Random(1),
      );
      expect(r.ok, isTrue);
      expect(r.steps.map((s) => s.step), ConnectionStep.values);
      expect(r.leftovers, isEmpty);
      expect(r.firstError, isNull);
      expect(r.accessLost, isFalse);
      expect(await remote.list(RelPath.root), isEmpty);
    });

    test('works on a real folder through StorageFolderRemote', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('ct_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      File(p.join(tmp.path, 'user-file.txt')).writeAsStringSync('mine');
      Directory(p.join(tmp.path, 'user-dir')).createSync();
      final StorageFolderRemote remote = StorageFolderRemote(
        LocalFolderAccess(),
        FolderRef(tmp.path),
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.ok, isTrue, reason: '${r.firstError}');
      final List<String> names =
          tmp.listSync().map((e) => p.basename(e.path)).toList()..sort();
      expect(names, ['user-dir', 'user-file.txt']);
      expect(
        File(p.join(tmp.path, 'user-file.txt')).readAsStringSync(),
        'mine',
      );
    });

    test(
      'names are random, hidden-style, and never parse as snapshots',
      () async {
        final List<String> names = <String>[];
        for (int i = 0; i < 20; i++) {
          final FailingRemote remote = FailingRemote(
            FakeRemoteStorage(),
            (op, path) => null,
          );
          await testRemoteStorage(remote, random: Random(i));
          names.add(
            remote.calls
                .firstWhere((c) => c.startsWith('createFolder'))
                .split(' ')
                .last,
          );
        }
        expect(names.toSet().length, 20);
        for (final String n in names) {
          expect(n, matches(RegExp(r'^\.save-sync-test-[0-9a-f]{8}$')));
          expect(SnapshotName.tryParse(n), isNull);
        }
      },
    );

    test('writes only a few bytes', () async {
      final FakeRemoteStorage remote = FakeRemoteStorage();
      int? length;
      final FailingRemote spy = FailingRemote(remote, (op, path) => null);
      await testRemoteStorage(spy);
      // Re-run with a remote that records the upload length.
      final _LengthSpy s = _LengthSpy(remote);
      await testRemoteStorage(s);
      length = s.length;
      expect(length, lessThanOrEqualTo(16));
      expect(length, greaterThan(0));
    });

    final failures = <(String, ConnectionStep, String)>[
      ('list', ConnectionStep.list, 'list'),
      ('createFolder', ConnectionStep.createFolder, 'createFolder'),
      ('upload', ConnectionStep.writeFile, 'upload'),
      ('stat', ConnectionStep.checkSize, 'stat'),
    ];
    for (final (op, step, _) in failures) {
      test('a failing $op stops at ${step.name} and cleans up', () async {
        final FakeRemoteStorage inner = FakeRemoteStorage();
        final FailingRemote remote = FailingRemote(
          inner,
          (o, path) => o == op ? const StorageOtherError('nope') : null,
        );
        final ConnectionTestResult r = await testRemoteStorage(remote);
        expect(r.ok, isFalse);
        expect(r.firstFailure!.step, step);
        expect(r.steps.last.step, step, reason: 'later steps are skipped');
        expect(r.firstError, isA<StorageOtherError>());
        expect(r.leftovers, isEmpty);
        expect(await inner.list(RelPath.root), isEmpty);
      });
    }

    test(
      'a storage that cannot rename a folder is caught at the folder step',
      () async {
        final FakeRemoteStorage inner = FakeRemoteStorage();
        final FailingRemote remote = FailingRemote(
          inner,
          (op, path) =>
              op == 'rename' && path.name.startsWith(connectionTestPrefix)
              ? const StorageOtherError(
                  'This storage location cannot rename items.',
                )
              : null,
        );
        final ConnectionTestResult r = await testRemoteStorage(remote);
        expect(r.firstFailure!.step, ConnectionStep.renameFolder);
        expect(r.firstError!.message, contains('cannot rename'));
        expect(r.leftovers, isEmpty);
        expect(await inner.list(RelPath.root), isEmpty);
      },
    );

    test('a failing file rename is reported and cleaned up', () async {
      final FakeRemoteStorage inner = FakeRemoteStorage();
      final FailingRemote remote = FailingRemote(
        inner,
        (op, path) => op == 'rename' && path.name == 'probe.tmp'
            ? const StorageOtherError('x')
            : null,
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.firstFailure!.step, ConnectionStep.renameFile);
      expect(await inner.list(RelPath.root), isEmpty);
    });

    test('access lost at the first step is its own kind', () async {
      final FakeFolderAccess fake = FakeFolderAccess()..lostAccess.add('/r');
      final StorageFolderRemote remote = StorageFolderRemote(
        fake,
        const FolderRef('/r'),
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.ok, isFalse);
      expect(r.accessLost, isTrue);
      expect(r.steps, hasLength(1));
      expect(r.firstError!.message, isNotEmpty);
    });

    test('a failing delete leaves names that are reported', () async {
      final FakeRemoteStorage inner = FakeRemoteStorage();
      final FailingRemote remote = FailingRemote(
        inner,
        (op, path) =>
            op == 'delete' ? const StorageOtherError('read-only') : null,
      );
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.ok, isFalse);
      expect(r.firstFailure!.step, ConnectionStep.deleteFile);
      expect(r.leftovers, isNotEmpty);
      for (final String n in r.leftovers) {
        expect(n, startsWith(connectionTestPrefix));
      }
    });

    test('does not touch entries it did not create', () async {
      final FakeRemoteStorage inner = FakeRemoteStorage();
      await inner.createFolder(RelPath(['user']));
      final FailingRemote remote = FailingRemote(
        inner,
        (op, path) => op == 'upload' ? const StorageOtherError('x') : null,
      );
      await testRemoteStorage(remote);
      expect((await inner.list(RelPath.root)).map((e) => e.name), ['user']);
      expect(
        remote.calls.where(
          (c) => c.startsWith('delete') && !c.contains(connectionTestPrefix),
        ),
        isEmpty,
      );
    });

    test('an unexpected exception is wrapped, not thrown', () async {
      final RemoteStorage remote = _ThrowingRemote();
      final ConnectionTestResult r = await testRemoteStorage(remote);
      expect(r.ok, isFalse);
      expect(r.firstError, isA<StorageOtherError>());
    });
  });
}

class _LengthSpy extends FailingRemote {
  _LengthSpy(RemoteStorage inner) : super(inner, (op, path) => null);
  int? length;
  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) {
    this.length = length;
    return super.upload(path, data, length: length);
  }
}

class _ThrowingRemote extends FakeRemoteStorage {
  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) =>
      throw StateError('surprise');
}
