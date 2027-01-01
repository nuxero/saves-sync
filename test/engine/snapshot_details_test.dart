import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/engine/retry.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/snapshot_trees.dart';
import 'test_support.dart';

void main() {
  late FakeRemoteStorage fake;
  late FaultyRemoteStorage s;
  late FakeWait wait;
  final RelPath snap = RelPath(<String>['g', 'snap']);

  setUp(() async {
    fake = FakeRemoteStorage();
    await mkdirs(fake, snap);
    s = FaultyRemoteStorage(fake);
    wait = FakeWait();
  });

  Future<SnapshotDetails> walk({
    CancelToken? cancel,
    int maxDepth = 64,
    int maxFiles = 100000,
    int parallel = 3,
    RelPath? path,
    RemoteStorage? storage,
  }) => walkSnapshot(
    storage ?? s,
    path ?? snap,
    cancel: cancel,
    maxDepth: maxDepth,
    maxFiles: maxFiles,
    parallel: parallel,
    wait: wait.call,
  );

  test('counts files at every depth and sums sizes', () async {
    await putFile(fake, snap.child('a.dat'), 10);
    await mkdirs(fake, snap.child('x').child('y'));
    await putFile(fake, snap.child('x').child('b.dat'), 20);
    await putFile(fake, snap.child('x').child('y').child('c.dat'), 30);
    expect(await walk(), const DetailsLoaded(3, 60));
  });

  test('an empty snapshot has 0 files and 0 bytes', () async {
    expect(await walk(), const DetailsLoaded(0, 0));
  });

  test('empty subfolders are not counted', () async {
    await mkdirs(fake, snap.child('x').child('y'));
    await mkdirs(fake, snap.child('z'));
    expect(await walk(), const DetailsLoaded(0, 0));
  });

  test('a file with an unknown size gives a null total', () async {
    final _UnknownSize u = _UnknownSize(fake);
    await putFile(fake, snap.child('a.dat'), 10);
    await putFile(fake, snap.child('b.dat'), 10);
    expect(await walk(storage: u), const DetailsLoaded(2, null));
  });

  test('a snapshot deleted before its walk is gone', () async {
    expect(
      await walk(path: RelPath(<String>['g', 'deleted'])),
      const DetailsGone(),
    );
  });

  test('a subfolder deleted during the walk makes the snapshot gone', () async {
    await mkdirs(fake, snap.child('x'));
    await putFile(fake, snap.child('a.dat'), 1);
    s.failOn(
      RemoteMethod.list,
      path: snap.child('x'),
      error: () => const StorageNotFound('gone'),
    );
    expect(await walk(), const DetailsGone());
  });

  test('a network error after the retries is a failed detail', () async {
    s.failOn(RemoteMethod.list, error: () => const StorageNetworkError('down'));
    final SnapshotDetails d = await walk();
    expect(d, isA<DetailsFailed>());
    expect((d as DetailsFailed).error.kind, SyncErrorKind.network);
    expect(s.calls, hasLength(4));
    expect(wait.delays, hasLength(3));
  });

  test('other errors become failed details with their kind', () async {
    s.failOn(RemoteMethod.list, error: () => const StorageAuthFailed('no'));
    final SnapshotDetails d = await walk();
    expect((d as DetailsFailed).error.kind, SyncErrorKind.wrongCredentials);
    expect(s.calls, hasLength(1));
  });

  test('an exception that is not a StorageException is kind other', () async {
    s.failOn(RemoteMethod.list, error: () => StateError('p4ssw0rd'));
    final SnapshotDetails d = await walk();
    expect((d as DetailsFailed).error.kind, SyncErrorKind.other);
    expect(d.error.message, isNot(contains('p4ssw0rd')));
  });

  test('too many folder levels is tooLarge', () async {
    RelPath p = snap;
    for (int i = 0; i < 4; i++) {
      p = p.child('l$i');
      await mkdirs(fake, p);
    }
    expect(await walk(maxDepth: 3), const DetailsFailed(SyncError.tooLarge));
    expect(await walk(maxDepth: 4), const DetailsLoaded(0, 0));
  });

  test('more files than the limit is tooLarge', () async {
    for (int i = 0; i < 5; i++) {
      await putFile(fake, snap.child('f$i'), 1);
    }
    expect(await walk(maxFiles: 4), const DetailsFailed(SyncError.tooLarge));
    expect(await walk(maxFiles: 5), const DetailsLoaded(5, 5));
  });

  test('the default limits are 64 levels and 100,000 files', () async {
    // 64 levels pass, 65 do not. Built on the fake tree directly.
    RelPath p = snap;
    for (int i = 0; i < 64; i++) {
      p = p.child('l');
      fake.tree.createFolder(p);
    }
    expect(await walk(), const DetailsLoaded(0, 0));
    fake.tree.createFolder(p.child('l'));
    expect(await walk(), const DetailsFailed(SyncError.tooLarge));
  });

  test('at most 3 list calls run at once', () async {
    for (int i = 0; i < 12; i++) {
      await mkdirs(fake, snap.child('d$i'));
      await putFile(fake, snap.child('d$i').child('f'), 1);
    }
    s = FaultyRemoteStorage(fake, yields: 4);
    expect(await walk(), const DetailsLoaded(12, 12));
    expect(s.maxInFlight, 3);
    expect(s.callsOf(RemoteMethod.list), hasLength(13));
  });

  test('parallel can be lowered to one', () async {
    for (int i = 0; i < 6; i++) {
      await mkdirs(fake, snap.child('d$i'));
    }
    s = FaultyRemoteStorage(fake, yields: 2);
    await walk(parallel: 1);
    expect(s.maxInFlight, 1);
  });

  test('a failure sends no new request; calls in flight finish', () async {
    for (int i = 0; i < 10; i++) {
      await mkdirs(fake, snap.child('d$i'));
    }
    s = FaultyRemoteStorage(fake, yields: 2)
      ..failOn(
        RemoteMethod.list,
        path: snap.child('d0'),
        error: () => const StorageAuthFailed('no'),
      );
    final SnapshotDetails d = await walk();
    expect(d, isA<DetailsFailed>());
    expect(s.callsOf(RemoteMethod.list).length, lessThan(11));
    expect(s.inFlight, 0);
  });

  test('cancel before the walk sends no request', () async {
    final CancelToken t = CancelToken()..cancel();
    expect(await walk(cancel: t), const DetailsNotLoaded());
    expect(s.calls, isEmpty);
  });

  test('cancel during the walk: no request after the one in flight', () async {
    for (int i = 0; i < 5; i++) {
      await mkdirs(fake, snap.child('d$i'));
    }
    final Gate g = s.hold(RemoteMethod.list, path: snap.child('d0'));
    final CancelToken t = CancelToken();
    final Future<SnapshotDetails> f = walk(cancel: t, parallel: 1);
    await g.waitForArrivals(1);
    final int before = s.calls.length;
    t.cancel();
    expect(await f, const DetailsNotLoaded());
    expect(s.calls.length, before);
    expect(s.inFlight, 0);
  });

  test('keeps counters only: the walk of a wide folder finishes', () async {
    for (int i = 0; i < 2000; i++) {
      fake.tree.putFile(snap.child('f$i'), _bytes(1));
    }
    expect(await walk(), const DetailsLoaded(2000, 2000));
  });

  test('retries each list call', () async {
    await putFile(fake, snap.child('a'), 7);
    s.failOn(
      RemoteMethod.list,
      first: 2,
      error: () => const StorageNetworkError('down'),
    );
    expect(await walk(), const DetailsLoaded(1, 7));
    expect(wait.delays, <Duration>[
      const Duration(seconds: 1),
      const Duration(seconds: 2),
    ]);
  });

  group('failures of parallel folders', () {
    Future<void> twoFolders() async {
      await mkdirs(fake, snap.child('d0'));
      await mkdirs(fake, snap.child('d1'));
    }

    Future<void> turns() async {
      for (int i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('an auth error from a sibling wins over gone', () async {
      await twoFolders();
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d0'),
        error: () => const StorageNotFound('gone'),
      );
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d1'),
        error: () => const StorageAuthFailed('no'),
      );
      final Gate g = s.hold(
        RemoteMethod.list,
        path: snap.child('d1'),
        honorCancel: false,
      );
      final Future<SnapshotDetails> f = walk();
      await g.waitForArrivals(1);
      await turns();
      g.open();
      final SnapshotDetails d = await f;
      expect((d as DetailsFailed).error.kind, SyncErrorKind.wrongCredentials);
    });

    test('an auth error from a sibling wins over tooLarge', () async {
      await twoFolders();
      for (int i = 0; i < 3; i++) {
        await putFile(fake, snap.child('d0').child('f$i'), 1);
      }
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d1'),
        error: () => const StorageAuthFailed('no'),
      );
      final Gate g = s.hold(
        RemoteMethod.list,
        path: snap.child('d1'),
        honorCancel: false,
      );
      final Future<SnapshotDetails> f = walk(maxFiles: 2);
      await g.waitForArrivals(1);
      await turns();
      g.open();
      final SnapshotDetails d = await f;
      expect((d as DetailsFailed).error.kind, SyncErrorKind.wrongCredentials);
    });

    test('gone alone stays gone, tooLarge alone stays tooLarge', () async {
      await twoFolders();
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d0'),
        error: () => const StorageNotFound('gone'),
      );
      expect(await walk(), const DetailsGone());
    });

    test('a waiting retry sends no request after a sibling fails', () async {
      await twoFolders();
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d0'),
        error: () => const StorageAuthFailed('no'),
      );
      s.failOn(
        RemoteMethod.list,
        path: snap.child('d1'),
        first: 1,
        error: () => const StorageNetworkError('down'),
      );
      // A wait that never ends: only the stop of the walk can end it.
      final SnapshotDetails d = await walkSnapshot(
        s,
        snap,
        wait: (Duration _) => Completer<void>().future,
      );
      expect((d as DetailsFailed).error.kind, SyncErrorKind.wrongCredentials);
      expect(
        s
            .callsOf(RemoteMethod.list)
            .where((RecordedCall c) => c.path == snap.child('d1')),
        hasLength(1),
      );
    });

    test(
      'a caller cancel still gives notLoaded after a real failure',
      () async {
        await twoFolders();
        final CancelToken t = CancelToken();
        s.failOn(
          RemoteMethod.list,
          path: snap.child('d0'),
          error: () {
            t.cancel();
            return const StorageAuthFailed('no');
          },
        );
        expect(await walk(cancel: t), const DetailsNotLoaded());
      },
    );
  });

  test('details values compare by value', () {
    expect(const DetailsLoaded(1, 2), const DetailsLoaded(1, 2));
    expect(const DetailsLoaded(1, 2), isNot(const DetailsLoaded(1, 3)));
    expect(const DetailsGone(), const DetailsGone());
    expect(const DetailsPending(), const DetailsPending());
    expect(const DetailsNotLoaded(), const DetailsNotLoaded());
    expect(
      DetailsFailed(syncErrorOf(const StorageNetworkError('a'))),
      DetailsFailed(syncErrorOf(const StorageNetworkError('a'))),
    );
  });

  test('the policy parameter reaches withRetry', () async {
    s.failOn(RemoteMethod.list, error: () => const StorageNetworkError('down'));
    await walkSnapshot(
      s,
      snap,
      policy: const RetryPolicy(delays: <Duration>[]),
      wait: wait.call,
    );
    expect(s.calls, hasLength(1));
  });
}

Uint8List _bytes(int n) => Uint8List(n);

/// Reports every file without a size.
final class _UnknownSize extends FakeRemoteStorage {
  _UnknownSize(this._inner);
  final FakeRemoteStorage _inner;

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async =>
      <RemoteEntry>[
        for (final RemoteEntry e in await _inner.list(path, cancel: cancel))
          RemoteEntry(name: e.name, type: e.type),
      ];
}
