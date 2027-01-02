import 'dart:typed_data';

import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/push_plan.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/recording_folder_access.dart';
import '../fakes/target_trees.dart';
import 'test_support.dart';

/// Everything a push test needs, wired together (spec `push`, design 12.3).
/// The target is `target-locator` on a fake folder access, the remote is the
/// storage folder remote `testRemote` on a fake remote storage.
final class PushHarness {
  PushHarness({
    this.deviceName = 'deck',
    DateTime? now,
    PushLimits limits = const PushLimits(),
    bool smallTarget = true,
    Remote? remote,
  }) : now = now ?? DateTime.utc(2025, 3, 1, 12, 0, 0),
       remote = remote ?? testRemote {
    rec = RecordingFolderAccess(folder);
    faulty = FaultyRemoteStorage(fake, yields: 1);
    opener = FakeRemoteOpener(faulty);
    config = InMemoryConfigRepository(cfg);
    service = PushService(
      opener: opener,
      target: rec,
      config: config,
      journal: journal,
      coordinator: coordinator,
      log: log,
      limits: limits,
      wait: wait.call,
      now: () => this.now,
    );
    if (smallTarget) files = buildSmallTarget(folder, 'target-locator');
  }

  final String? deviceName;
  DateTime now;
  final Remote remote;

  final FakeFolderAccess folder = FakeFolderAccess();
  late final RecordingFolderAccess rec;
  final FakeRemoteStorage fake = FakeRemoteStorage();
  late final FaultyRemoteStorage faulty;
  late final FakeRemoteOpener opener;
  late final InMemoryConfigRepository config;
  final InMemoryOperationJournal journal = InMemoryOperationJournal();
  final OperationCoordinator coordinator = OperationCoordinator();
  final InMemoryOperationLog log = InMemoryOperationLog();
  final FakeWait wait = FakeWait();
  late final PushService service;
  Map<String, Uint8List> files = <String, Uint8List>{};

  AppConfig get cfg => AppConfig(
    device: DeviceSettings(deviceName: deviceName),
    remotes: <Remote>[remote],
    games: const <Game>[testGame],
  );

  /// The snapshot name a push at [now] makes.
  String get snapshotName => _name(now);
  static String _name(DateTime t) {
    String p(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${p(t.month)}-${p(t.day)}_${p(t.hour)}-${p(t.minute)}-'
        '${p(t.second)}_deck';
  }

  RelPath get gameFolder => RelPath(<String>[testGameFolder]);
  RelPath inGame(String name) => gameFolder.child(name);

  OperationRun<PushResult> start({Set<PushWarningKind>? confirmed}) => service
      .start(cfg, testGame.id, confirmed: confirmed ?? <PushWarningKind>{});

  Future<PushResult> push({Set<PushWarningKind>? confirmed}) =>
      start(confirmed: confirmed).result;

  /// Names in the game folder on the remote, or null when it is missing.
  List<String>? remoteNames() => fake.tree.exists(gameFolder)
      ? fake.tree
            .list(gameFolder)
            .map(((String, bool, int?) e) => e.$1)
            .toList()
      : null;

  /// Pushed files of the snapshot [name], as path to bytes.
  Map<String, List<int>> snapshotFiles(String name) => <String, List<int>>{
    for (final MapEntry<String, List<int>?> e
        in fake.tree.clone().dump().entries)
      if (e.value != null && e.key.startsWith('$testGameFolder/$name/'))
        e.key.substring('$testGameFolder/$name/'.length): e.value!,
  };
}
