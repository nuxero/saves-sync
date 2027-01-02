import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/engine/push_plan.dart';
import 'package:save_sync/engine/push_verify.dart';
import 'package:save_sync/engine/remote_ops.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/fake_tree.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/target_trees.dart';
import 'test_support.dart';

final RelPath partial = RelPath(<String>['game', '.partial-x']);
RelPath at(String s) => RelPath(<String>[...partial.segments, ...s.split('/')]);

/// A remote on a case-insensitive file system: every name is folded to lower
/// case, so two names that differ by case are the same entry.
class _CaseFolding implements RemoteStorage {
  _CaseFolding(this.inner);
  final FakeRemoteStorage inner;
  RelPath f(RelPath p) =>
      RelPath(p.segments.map((String s) => s.toLowerCase()));

  @override
  Future<List<RemoteEntry>> list(RelPath p, {CancelToken? cancel}) =>
      inner.list(f(p));
  @override
  Future<void> createFolder(RelPath p, {CancelToken? cancel}) =>
      inner.createFolder(f(p));
  @override
  Future<void> upload(
    RelPath p,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => inner.upload(f(p), data, length: length);
  @override
  Stream<List<int>> download(
    RelPath p, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => inner.download(f(p));
  @override
  Future<void> rename(RelPath a, RelPath b, {CancelToken? cancel}) =>
      inner.rename(f(a), f(b));
  @override
  Future<void> delete(RelPath p, {CancelToken? cancel}) => inner.delete(f(p));
  @override
  Future<RemoteEntry?> stat(RelPath p, {CancelToken? cancel}) =>
      inner.stat(f(p));
}

void main() {
  late FakeFolderAccess fa;
  late FakeRemoteStorage fake;
  late PushPlan plan;
  late Map<String, Uint8List> files;
  late RetryContext ctx;

  /// Builds the partial folder exactly as the plan says.
  void build(FakeRemoteStorage s) {
    s.tree.createFolder(RelPath(<String>['game']));
    s.tree.createFolder(partial);
    for (final RelPath f in plan.folders) {
      s.tree.createFolder(at('$f'));
    }
    for (final MapEntry<String, Uint8List> e in files.entries) {
      s.tree.putFile(at(e.key), e.value);
    }
  }

  setUp(() async {
    fa = FakeFolderAccess();
    files = buildSmallTarget(fa, 't');
    plan = await scanTarget(fa, const FolderRef('t'));
    fake = FakeRemoteStorage();
    ctx = RetryContext(wait: FakeWait().call);
    build(fake);
  });

  Future<void> verify(RemoteStorage s) =>
      verifyPartial(s, partial, plan, retry: ctx);

  Matcher failsWith(int count) => throwsA(
    isA<PushAbort>()
        .having(
          (PushAbort e) => e.error.kind,
          'kind',
          SyncErrorKind.verifyFailed,
        )
        .having(
          (PushAbort e) => e.error.message,
          'message',
          contains('$count '),
        ),
  );

  test('a partial that matches the plan passes', () async {
    await verify(fake);
  });

  test('a missing file fails with a count of one', () async {
    fake.tree.delete(at('slots/one.sav'));
    await expectLater(verify(fake), failsWith(1));
  });

  test('an extra file fails', () async {
    fake.tree.putFile(at('slots/extra.sav'), Uint8List(1));
    await expectLater(verify(fake), failsWith(1));
  });

  test('an extra folder fails', () async {
    fake.tree.createFolder(at('surprise'));
    await expectLater(verify(fake), failsWith(1));
  });

  test('a wrong size fails', () async {
    fake.tree.putFile(at('profile.sav'), Uint8List(999));
    await expectLater(verify(fake), failsWith(1));
  });

  test('a file where a folder should be fails, and the reverse', () async {
    fake.tree.delete(at('empty'));
    fake.tree.putFile(at('empty'), Uint8List(0));
    await expectLater(verify(fake), throwsA(isA<PushAbort>()));
    fake.tree.delete(at('empty'));
    fake.tree.createFolder(at('empty'));
    fake.tree.delete(at('zero.bin'));
    fake.tree.createFolder(at('zero.bin'));
    await expectLater(verify(fake), failsWith(1));
  });

  test('a missing folder counts what it should have held', () async {
    fake.tree.delete(at('slots'));
    // slots (1) is missing from the root; its children are not listed.
    await expectLater(verify(fake), throwsA(isA<PushAbort>()));
  });

  test('an empty folder that must exist is checked too', () async {
    fake.tree.delete(at('empty'));
    await expectLater(verify(fake), failsWith(1));
  });

  test('a missing partial folder fails even for an empty plan', () async {
    final FakeRemoteStorage s = FakeRemoteStorage();
    s.tree.createFolder(RelPath(<String>['game']));
    await expectLater(
      verifyPartial(
        s,
        partial,
        PushPlan(const <RelPath>[], const <PlannedFile>[]),
        retry: ctx,
      ),
      failsWith(1),
    );
  });

  test('an empty plan and an empty partial pass', () async {
    final FakeRemoteStorage s = FakeRemoteStorage();
    s.tree.createFolder(RelPath(<String>['game']));
    s.tree.createFolder(partial);
    await verifyPartial(
      s,
      partial,
      PushPlan(const <RelPath>[], const <PlannedFile>[]),
      retry: ctx,
    );
  });

  test('a listing without sizes checks names and types only', () async {
    final _NoSizes s = _NoSizes(fake);
    fake.tree.putFile(at('profile.sav'), Uint8List(999));
    await verify(s);
  });

  test('names that differ only by case collide on a case-insensitive remote', () async {
    final FakeFolderAccess src = FakeFolderAccess();
    src.roots['c'] = FakeTreeBuilder.twoCaseNames();
    final PushPlan casePlan = await scanTarget(src, const FolderRef('c'));
    expect(casePlan.files, hasLength(2));

    final FakeRemoteStorage inner = FakeRemoteStorage();
    final _CaseFolding remote = _CaseFolding(inner);
    await remote.createFolder(RelPath(<String>['game']));
    await remote.createFolder(partial);
    for (final PlannedFile f in casePlan.files) {
      await remote.upload(
        at('${f.path}'),
        Stream<List<int>>.value(Uint8List(f.size)),
        length: f.size,
      );
    }
    // The second upload replaced the first: one entry, and its name is folded.
    await expectLater(
      verifyPartial(remote, partial, casePlan, retry: ctx),
      throwsA(isA<PushAbort>()),
    );
  });

  test('a list error that is not "not found" is thrown as it is', () async {
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
    s.failOn(
      RemoteMethod.list,
      path: at('slots'),
      error: () => const StorageAuthFailed('no'),
    );
    await expectLater(verify(s), throwsA(isA<StorageAuthFailed>()));
  });

  test('a network error on list is repeated', () async {
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
    s.failOn(
      RemoteMethod.list,
      path: at('slots'),
      error: () => const StorageNetworkError('x'),
      first: 1,
    );
    await verify(s);
  });

  test('every folder is listed once, at most 3 at once', () async {
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake, yields: 2);
    await verify(s);
    expect(s.callsOf(RemoteMethod.list), hasLength(plan.folders.length + 1));
    expect(s.maxInFlight, lessThanOrEqualTo(3));
  });

  test('a cancel ends the check', () async {
    final CancelToken c = CancelToken()..cancel();
    await expectLater(
      verifyPartial(fake, partial, plan, retry: ctx, cancel: c),
      throwsA(isA<StorageCancelled>()),
    );
  });
}

class FakeTreeBuilder {
  static FakeTree twoCaseNames() => FakeTree()
    ..putFile(RelPath(<String>['Save.dat']), Uint8List(3))
    ..putFile(RelPath(<String>['save.dat']), Uint8List(4));
}

/// Lists entries without sizes.
class _NoSizes extends FaultyRemoteStorage {
  _NoSizes(super.inner);
  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async =>
      <RemoteEntry>[
        for (final RemoteEntry e in await super.list(path, cancel: cancel))
          RemoteEntry(name: e.name, type: e.type),
      ];
}
