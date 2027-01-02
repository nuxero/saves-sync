import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/engine/push_plan.dart';
import 'package:save_sync/engine/push_upload.dart';
import 'package:save_sync/engine/remote_ops.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/target_trees.dart';
import 'test_support.dart';

const FolderRef root = FolderRef('t');
final RelPath dest = RelPath(<String>['partial']);
StorageNetworkError net() => const StorageNetworkError('net');

/// Reads files through [inner] but lets a test change what `openRead` gives.
class _TweakedReader implements FolderReader {
  _TweakedReader(this.inner, this.tweak);
  final FolderReader inner;
  final Stream<List<int>> Function(String path, Stream<List<int>> s) tweak;

  @override
  Stream<List<int>> openRead(FolderRef r, RelPath f) =>
      tweak(f.toString(), inner.openRead(r, f));
  @override
  Stream<FolderEntry> walk(FolderRef r, {CancelToken? cancel}) =>
      inner.walk(r, cancel: cancel);
  @override
  Future<List<FolderEntry>> list(
    FolderRef r,
    RelPath f, {
    CancelToken? cancel,
  }) => inner.list(r, f, cancel: cancel);
  @override
  Future<FolderEntry?> stat(FolderRef r, RelPath p) => inner.stat(r, p);
  @override
  Future<int?> freeSpace(FolderRef r) => inner.freeSpace(r);
  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) =>
      inner.compare(a, b);
}

/// A storage that turns every error of a broken upload into a network error,
/// as `WebDavStorage` does for a write error (design D10).
class _NetworkErrorsOnUpload extends FaultyRemoteStorage {
  _NetworkErrorsOnUpload(super.inner);
  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async {
    try {
      await super.upload(
        path,
        data,
        length: length,
        onProgress: onProgress,
        cancel: cancel,
      );
    } catch (_) {
      throw const StorageNetworkError('The connection broke.');
    }
  }
}

Future<void> prepareFolders(RemoteStorage s, PushPlan plan) async {
  await s.createFolder(dest);
  for (final RelPath f in plan.folders) {
    await s.createFolder(RelPath(<String>[...dest.segments, ...f.segments]));
  }
}

void main() {
  late FakeFolderAccess fa;
  late FakeRemoteStorage fake;
  late FakeWait wait;
  late RetryContext ctx;
  late Map<String, Uint8List> files;
  late PushPlan plan;

  setUp(() async {
    fa = FakeFolderAccess();
    fake = FakeRemoteStorage();
    wait = FakeWait();
    ctx = RetryContext(wait: wait.call);
    files = buildSmallTarget(fa, 't');
    plan = await scanTarget(fa, root);
  });

  Future<void> run(
    RemoteStorage s, {
    FolderReader? source,
    int parallel = 3,
    CancelToken? cancel,
    UploadProgress? onProgress,
  }) async {
    await prepareFolders(s, plan);
    await uploadAll(
      source: source ?? fa,
      sourceRoot: root,
      storage: s,
      destination: dest,
      files: plan.files,
      parallel: parallel,
      cancel: cancel ?? CancelToken(),
      retry: ctx,
      onProgress: onProgress,
    );
  }

  test('every file arrives with the same bytes at the same path', () async {
    await run(fake);
    for (final MapEntry<String, Uint8List> e in files.entries) {
      expect(
        fake.tree.read(RelPath(<String>['partial', ...e.key.split('/')])),
        e.value,
        reason: e.key,
      );
    }
  });

  test('progress ends at the totals and counts files', () async {
    final List<(int, int)> seen = <(int, int)>[];
    await run(fake, onProgress: (int f, int b) => seen.add((f, b)));
    expect(seen.last, (plan.files.length, plan.totalBytes));
    expect(
      seen.map(((int, int) p) => p.$2).reduce((int a, int b) => a > b ? a : b),
      plan.totalBytes,
    );
  });

  test('at most the given number of uploads run at once', () async {
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake, yields: 3);
    await run(s, parallel: 3);
    expect(s.maxInFlight, 3);
    expect(s.callsOf(RemoteMethod.upload), hasLength(plan.files.length));

    final FaultyRemoteStorage one = FaultyRemoteStorage(
      FakeRemoteStorage(),
      yields: 3,
    );
    await run(one, parallel: 1);
    expect(one.maxInFlight, 1);
  });

  test('no files: returns at once', () async {
    await uploadAll(
      source: fa,
      sourceRoot: root,
      storage: fake,
      destination: dest,
      files: const <PlannedFile>[],
      parallel: 3,
      cancel: CancelToken(),
    );
  });

  test(
    'a network error is repeated with a fresh stream and takes its bytes back',
    () async {
      final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
      s.cutUpload(
        RelPath(<String>['partial', 'big.bin']),
        afterBytes: 300 * 1024,
        first: 1,
        error: net,
      );
      final List<int> bytes = <int>[];
      await run(s, parallel: 1, onProgress: (int f, int b) => bytes.add(b));
      expect(wait.delays, hasLength(1));
      expect(
        fake.tree.read(RelPath(<String>['partial', 'big.bin'])),
        files['big.bin'],
      );
      // The bytes of the cut attempt were taken back.
      bool dropped = false;
      for (int i = 1; i < bytes.length; i++) {
        if (bytes[i] < bytes[i - 1]) dropped = true;
      }
      expect(dropped, isTrue);
      expect(bytes.every((int b) => b <= plan.totalBytes), isTrue);
      expect(bytes.last, plan.totalBytes);
    },
  );

  test('network errors to the end fail with that error', () async {
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
    s.failOn(RemoteMethod.upload, error: net);
    await expectLater(run(s, parallel: 1), throwsA(isA<StorageNetworkError>()));
    expect(s.callsOf(RemoteMethod.upload), hasLength(4));
  });

  group('source changed', () {
    test('a file that is shorter than scanned', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'profile.sav'
            ? s.map((List<int> c) => c.sublist(0, c.length - 1))
            : s,
      );
      final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
      await expectLater(
        run(s, source: r, parallel: 1),
        throwsA(
          isA<PushAbort>().having(
            (PushAbort e) => e.error.kind,
            'kind',
            SyncErrorKind.sourceChanged,
          ),
        ),
      );
      expect(wait.delays, isEmpty);
    });

    test('a file that is longer than scanned', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'slots/one.sav'
            ? (() async* {
                yield* s;
                yield <int>[1, 2, 3];
              })()
            : s,
      );
      await expectLater(
        run(FaultyRemoteStorage(fake), source: r),
        throwsA(
          isA<PushAbort>().having(
            (PushAbort e) => e.error.kind,
            'kind',
            SyncErrorKind.sourceChanged,
          ),
        ),
      );
    });

    test('a file that vanished', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'zero.bin'
            ? Stream<List<int>>.error(const StorageNotFound('gone'))
            : s,
      );
      await expectLater(
        run(FaultyRemoteStorage(fake), source: r),
        throwsA(
          isA<PushAbort>().having(
            (PushAbort e) => e.error.kind,
            'kind',
            SyncErrorKind.sourceChanged,
          ),
        ),
      );
    });

    test('an adapter that reports a network error is not repeated', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'profile.sav'
            ? s.map((List<int> c) => c.sublist(0, c.length - 1))
            : s,
      );
      final _NetworkErrorsOnUpload s = _NetworkErrorsOnUpload(fake);
      await expectLater(
        run(s, source: r, parallel: 1),
        throwsA(
          isA<PushAbort>().having(
            (PushAbort e) => e.error.kind,
            'kind',
            SyncErrorKind.sourceChanged,
          ),
        ),
      );
      expect(
        s
            .callsOf(RemoteMethod.upload)
            .where((RecordedCall c) => '${c.path}'.endsWith('profile.sav')),
        hasLength(1),
      );
      expect(wait.delays, isEmpty);
    });

    test('another read error is not a changed source', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'zero.bin'
            ? Stream<List<int>>.error(const StorageAccessLost('lost'))
            : s,
      );
      await expectLater(
        run(FaultyRemoteStorage(fake), source: r),
        throwsA(isA<StorageAccessLost>()),
      );
    });
  });

  group('failure and cancel', () {
    test('the first failure stops the files that did not start', () async {
      final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
      s.failOn(
        RemoteMethod.upload,
        error: () => const StorageOtherError('disk full'),
        first: 1,
      );
      await expectLater(run(s, parallel: 1), throwsA(isA<StorageOtherError>()));
      expect(s.callsOf(RemoteMethod.upload), hasLength(1));
    });

    test(
      'a real error wins over the cancels it caused in other workers',
      () async {
        final FaultyRemoteStorage s = FaultyRemoteStorage(fake, yields: 2);
        s.failOn(
          RemoteMethod.upload,
          path: RelPath(<String>['partial', 'zero.bin']),
          error: () => const StorageOtherError('disk full'),
        );
        await expectLater(
          run(s, parallel: 3),
          throwsA(isA<StorageOtherError>()),
        );
      },
    );

    test('sourceChanged wins over a real error', () async {
      final _TweakedReader r = _TweakedReader(
        fa,
        (String p, Stream<List<int>> s) => p == 'profile.sav'
            ? s.map((List<int> c) => c.sublist(0, c.length - 1))
            : s,
      );
      final FaultyRemoteStorage s = FaultyRemoteStorage(fake, yields: 2);
      s.failOn(
        RemoteMethod.upload,
        path: RelPath(<String>['partial', 'zero.bin']),
        error: () => const StorageOtherError('disk full'),
      );
      await expectLater(
        run(s, source: r, parallel: 3),
        throwsA(isA<PushAbort>()),
      );
    });

    test(
      'the user cancel ends with StorageCancelled and stops new files',
      () async {
        final CancelToken c = CancelToken();
        final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
        final Gate g = s.hold(RemoteMethod.upload);
        final Future<void> f = run(s, parallel: 1, cancel: c);
        await g.waitForArrivals(1);
        c.cancel();
        await expectLater(f, throwsA(isA<StorageCancelled>()));
        expect(s.callsOf(RemoteMethod.upload), hasLength(1));
        expect(g.sawCancelledToken, isTrue);
      },
    );
  });
}
