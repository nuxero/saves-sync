import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/ui/providers.dart';

import '../engine/test_support.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/snapshot_trees.dart';

void main() {
  late FakeRemoteStorage fake;
  late FaultyRemoteStorage s;
  late FakeRemoteOpener opener;
  late InMemoryConfigRepository repo;
  final RelPath game = RelPath(<String>[testGameFolder]);

  setUp(() async {
    fake = FakeRemoteStorage();
    s = FaultyRemoteStorage(fake);
    opener = FakeRemoteOpener(s);
    repo = InMemoryConfigRepository(testConfig());
    await putSnapshot(
      fake,
      game,
      '2025-01-10_10-00-00_laptop',
      files: <SnapFile>[('a.dat', 3)],
    );
  });

  ProviderContainer container() {
    final ProviderContainer c = ProviderContainer(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(InMemoryOperationLog()),
        remoteOpenerProvider.overrideWithValue(opener),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('without an override the opener provider says it was not wired', () {
    final ProviderContainer c = ProviderContainer();
    addTearDown(c.dispose);
    expect(() => c.read(remoteOpenerProvider), throwsA(anything));
  });

  test('the listing provider uses the opener and the log', () async {
    final ProviderContainer c = container();
    expect(c.read(snapshotListingProvider), isA<SnapshotListing>());
  });

  test(
    'the provider delivers the states and ends with complete details',
    () async {
      final ProviderContainer c = container();
      final List<SnapshotListState> seen = <SnapshotListState>[];
      c.listen(snapshotListProvider('g1'), (
        AsyncValue<SnapshotListState>? _,
        AsyncValue<SnapshotListState> next,
      ) {
        final SnapshotListState? v = next.value;
        if (v != null) seen.add(v);
      }, fireImmediately: true);
      await eventually(
        () =>
            seen.isNotEmpty &&
            seen.last is ListReady &&
            (seen.last as ListReady).detailsComplete &&
            opener.closeCount == 1,
        reason: 'complete details and a closed handle',
      );
    },
  );

  test(
    'disposing the provider cancels a held list call and closes the handle',
    () async {
      final Gate g = s.hold(RemoteMethod.list);
      final ProviderContainer c = container();
      final ProviderSubscription<AsyncValue<SnapshotListState>> sub = c.listen(
        snapshotListProvider('g1'),
        (AsyncValue<SnapshotListState>? _, AsyncValue<SnapshotListState> _) {},
      );
      await g.waitForArrivals(1);
      expect(opener.closeCount, 0);
      sub.close();
      await eventually(
        () => opener.closeCount == 1 && s.inFlight == 0,
        reason: 'the handle closed after the dispose',
      );
      expect(g.sawCancelledToken, isTrue);
    },
  );

  test('ref.invalidate starts a new listing', () async {
    final ProviderContainer c = container();
    c.listen(
      snapshotListProvider('g1'),
      (AsyncValue<SnapshotListState>? _, AsyncValue<SnapshotListState> _) {},
    );
    await eventually(
      () => opener.openCount == 1 && opener.closeCount == 1,
      reason: 'the first listing done',
    );
    c.invalidate(snapshotListProvider('g1'));
    await eventually(
      () => opener.openCount == 2 && opener.closeCount == 2,
      reason: 'the second listing done',
    );
  });

  test(
    'a config change cancels the old listing and starts a new one',
    () async {
      final Gate g = s.hold(RemoteMethod.list);
      final ProviderContainer c = container();
      c.listen(
        snapshotListProvider('g1'),
        (AsyncValue<SnapshotListState>? _, AsyncValue<SnapshotListState> _) {},
      );
      await g.waitForArrivals(1);
      g.open();
      await eventually(
        () => opener.closeCount == 1,
        reason: 'the first listing done',
      );
      final Gate g2 = s.hold(RemoteMethod.list);
      c.invalidate(snapshotListProvider('g1'));
      await g2.waitForArrivals(1);
      // The user edits the remote: the config provider changes.
      await c.read(appConfigProvider.notifier).setDeviceName('handheld');
      await eventually(
        () => g2.sawCancelledToken && opener.openCount >= 3,
        reason: 'the old listing cancelled and a new one started',
      );
      g2.open();
      await eventually(
        () => opener.closeCount == opener.openCount,
        reason: 'every handle closed',
      );
    },
  );

  test('an unknown game arrives as a failed state, not as an error', () async {
    final ProviderContainer c = container();
    final List<AsyncValue<SnapshotListState>> seen =
        <AsyncValue<SnapshotListState>>[];
    c.listen(
      snapshotListProvider('nope'),
      (AsyncValue<SnapshotListState>? _, AsyncValue<SnapshotListState> next) =>
          seen.add(next),
      fireImmediately: true,
    );
    await eventually(
      () => seen.isNotEmpty && seen.last.value is ListFailed,
      reason: 'a failed state',
    );
    expect(seen.any((AsyncValue<SnapshotListState> v) => v.hasError), isFalse);
  });
}
