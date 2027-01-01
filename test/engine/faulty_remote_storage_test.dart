import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import 'test_support.dart';

void main() {
  late FakeRemoteStorage inner;
  late FaultyRemoteStorage s;
  final RelPath a = RelPath(<String>['a']);
  final RelPath ab = RelPath(<String>['a', 'b']);

  setUp(() async {
    inner = FakeRemoteStorage();
    await inner.createFolder(a);
    await inner.createFolder(ab);
    s = FaultyRemoteStorage(inner);
  });

  test('passes calls through and records them in order', () async {
    expect(await s.list(a), hasLength(1));
    expect(await s.stat(a), isNotNull);
    expect(s.calls.map((RecordedCall c) => c.toString()), <String>[
      'list(a)',
      'stat(a)',
    ]);
    expect(s.callsOf(RemoteMethod.stat), hasLength(1));
    expect(s.inFlight, 0);
  });

  test('failOn with first fails the first n calls only', () async {
    s.failOn(
      RemoteMethod.list,
      path: a,
      first: 2,
      error: () => const StorageNetworkError('down'),
    );
    await expectLater(s.list(a), throwsA(isA<StorageNetworkError>()));
    await expectLater(s.list(a), throwsA(isA<StorageNetworkError>()));
    expect(await s.list(a), hasLength(1));
    expect(s.inFlight, 0);
  });

  test('failOn with onAttempts fails the listed attempts', () async {
    s.failOn(
      RemoteMethod.stat,
      onAttempts: <int>{2},
      error: () => const StorageNetworkError('down'),
    );
    await s.stat(a);
    await expectLater(s.stat(a), throwsA(isA<StorageNetworkError>()));
    await s.stat(a);
  });

  test('under matches paths below, exact does not', () async {
    s.failOn(
      RemoteMethod.list,
      path: a,
      under: true,
      error: () => const StorageOtherError('x'),
    );
    await expectLater(s.list(ab), throwsA(isA<StorageOtherError>()));
    await expectLater(s.list(a), throwsA(isA<StorageOtherError>()));
    s = FaultyRemoteStorage(inner)
      ..failOn(
        RemoteMethod.list,
        path: a,
        error: () => const StorageOtherError('x'),
      );
    expect(await s.list(ab), isEmpty);
  });

  test('a gate holds a call until opened and sees the token', () async {
    final Gate g = s.hold(RemoteMethod.list, path: a);
    final CancelToken t = CancelToken();
    bool done = false;
    final Future<List<Object?>> f = s.list(a, cancel: t).then((
      List<Object?> v,
    ) {
      done = true;
      return v;
    });
    await g.waitForArrivals(1);
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    expect(s.inFlight, 1);
    g.open();
    expect(await f, hasLength(1));
    expect(g.tokens.single, same(t));
    expect(s.inFlight, 0);
  });

  test('a cancel ends a held call with StorageCancelled', () async {
    final Gate g = s.hold(RemoteMethod.list);
    final CancelToken t = CancelToken();
    final Future<void> f = s.list(a, cancel: t);
    final Future<void> check = expectLater(f, throwsA(isA<StorageCancelled>()));
    await g.waitForArrivals(1);
    t.cancel();
    await check;
    expect(g.sawCancelledToken, isTrue);
    expect(s.inFlight, 0);
  });

  test('maxInFlight counts overlapping calls', () async {
    s = FaultyRemoteStorage(inner, yields: 3);
    await Future.wait(<Future<Object?>>[s.list(a), s.list(a), s.stat(a)]);
    expect(s.maxInFlight, 3);
    expect(s.inFlight, 0);
  });

  test('upload, download, rename and delete go through', () async {
    await s.upload(
      a.child('f'),
      Stream<List<int>>.value(Uint8List.fromList(<int>[1, 2, 3])),
      length: 3,
    );
    final List<int> got = <int>[
      for (final List<int> c in await s.download(a.child('f')).toList()) ...c,
    ];
    expect(got, <int>[1, 2, 3]);
    await s.rename(a.child('f'), a.child('g'));
    await s.delete(a.child('g'));
    expect(s.calls.map((RecordedCall c) => c.method), <RemoteMethod>[
      RemoteMethod.upload,
      RemoteMethod.download,
      RemoteMethod.rename,
      RemoteMethod.delete,
    ]);
    expect(s.inFlight, 0);
  });

  group('FakeRemoteOpener', () {
    test('counts opens and closes, closes once', () {
      final FakeRemoteOpener o = FakeRemoteOpener(s);
      final RemoteHandle h = o.open(testRemote);
      expect(h.storage, same(s));
      h.close();
      h.close();
      expect(o.openCount, 1);
      expect(o.closeCount, 1);
      expect(o.opened.single, isA<StorageFolderRemote>());
    });

    test('throws the configured error', () {
      final FakeRemoteOpener o = FakeRemoteOpener(
        s,
        openError: const StorageOtherError('bad'),
      );
      expect(() => o.open(testRemote), throwsA(isA<StorageOtherError>()));
      expect(o.openCount, 0);
    });
  });
}
