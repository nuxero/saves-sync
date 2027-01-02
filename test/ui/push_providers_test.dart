import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/ui/providers.dart';

import '../engine/test_support.dart';
import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/target_trees.dart';

void main() {
  late FakeFolderAccess folder;
  late FakeRemoteStorage fake;
  late FaultyRemoteStorage faulty;
  late InMemoryConfigRepository repo;

  setUp(() {
    folder = FakeFolderAccess();
    buildSmallTarget(folder, 'target-locator');
    fake = FakeRemoteStorage();
    faulty = FaultyRemoteStorage(fake);
    repo = InMemoryConfigRepository(
      AppConfig(
        device: const DeviceSettings(deviceName: 'deck'),
        remotes: <Remote>[testRemote],
        games: const <Game>[testGame],
      ),
    );
  });

  ProviderContainer container({OperationCoordinator? coordinator}) {
    final ProviderContainer c = ProviderContainer(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(InMemoryOperationLog()),
        operationJournalProvider.overrideWithValue(InMemoryOperationJournal()),
        folderAccessProvider.overrideWithValue(folder),
        remoteOpenerProvider.overrideWithValue(FakeRemoteOpener(faulty)),
        if (coordinator != null)
          operationCoordinatorProvider.overrideWithValue(coordinator),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('the journal provider says it was not wired without an override', () {
    final ProviderContainer c = ProviderContainer();
    addTearDown(c.dispose);
    expect(() => c.read(operationJournalProvider), throwsA(anything));
  });

  test('the coordinator is one object per container', () {
    final ProviderContainer c = container();
    expect(
      identical(
        c.read(operationCoordinatorProvider),
        c.read(operationCoordinatorProvider),
      ),
      isTrue,
    );
  });

  test('the push service from the providers pushes', () async {
    final ProviderContainer c = container();
    final AppConfig config = await repo.load();
    final PushResult r = await c
        .read(pushServiceProvider)
        .start(config, testGame.id)
        .result;
    expect(r, isA<PushSucceeded>());
    expect(fake.tree.exists(RelPath(<String>[testGameFolder])), isTrue);
  });

  test('busyGamesProvider starts with the current value and follows the coordinator', () async {
    final OperationCoordinator coordinator = OperationCoordinator();
    final OperationLease early = coordinator.tryBegin(
      'early',
      OperationKind.push,
    )!;
    final ProviderContainer c = container(coordinator: coordinator);
    final List<Map<String, OperationKind>> seen =
        <Map<String, OperationKind>>[];
    c.listen(busyGamesProvider, (
      AsyncValue<Map<String, OperationKind>>? _,
      AsyncValue<Map<String, OperationKind>> next,
    ) {
      final Map<String, OperationKind>? v = next.value;
      if (v != null) seen.add(v);
    }, fireImmediately: true);
    await eventually(() => seen.isNotEmpty, reason: 'first value');
    expect(seen.first.keys, <String>['early']);

    final OperationLease l = coordinator.tryBegin('g1', OperationKind.push)!;
    await eventually(() => seen.last.containsKey('g1'), reason: 'g1 busy');
    l.release();
    early.release();
    await eventually(() => seen.last.isEmpty, reason: 'all free');
  });

  test('a running push shows its game as busy', () async {
    final ProviderContainer c = container();
    final Gate g = faulty.hold(RemoteMethod.list);
    final List<Set<String>> seen = <Set<String>>[];
    c.listen(busyGamesProvider, (
      AsyncValue<Map<String, OperationKind>>? _,
      AsyncValue<Map<String, OperationKind>> next,
    ) {
      final Map<String, OperationKind>? v = next.value;
      if (v != null) seen.add(v.keys.toSet());
    }, fireImmediately: true);
    final OperationRun<PushResult> run = c
        .read(pushServiceProvider)
        .start(await repo.load(), testGame.id);
    await g.waitForArrivals(1);
    await eventually(
      () => seen.any((Set<String> s) => s.contains('g1')),
      reason: 'busy',
    );
    g.open();
    await run.result;
    await eventually(() => seen.last.isEmpty, reason: 'free');
  });
}
