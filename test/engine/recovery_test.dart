import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/last_push.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/domain/operation_journal.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/recovery.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import 'test_support.dart';

const String snap = '2025-03-01_12-00-00_deck';
final RelPath game = RelPath(<String>[testGameFolder]);
final RelPath partial = game.child('.partial-$snap');
final RelPath finalP = game.child(snap);

JournalRecord record({
  String phase = phaseUploading,
  String id = 'rec1',
  String kind = pushJournalKind,
  String gameId = 'g1',
  String remoteId = 'r1',
  String snapshot = snap,
  String folder = testGameFolder,
}) => JournalRecord(
  id: id,
  kind: kind,
  gameId: gameId,
  started: DateTime.utc(2025, 3, 1, 12),
  fields: <String, String>{
    'remoteId': remoteId,
    'folder': folder,
    'snapshot': snapshot,
    'phase': phase,
  },
);

void main() {
  late FakeRemoteStorage fake;
  late FaultyRemoteStorage faulty;
  late FakeRemoteOpener opener;
  late InMemoryOperationJournal journal;
  late InMemoryConfigRepository config;
  late InMemoryOperationLog log;
  late OperationCoordinator coordinator;
  late FakeWait wait;
  late StartupRecovery recovery;

  AppConfig cfg({Iterable<Game>? games, Iterable<Remote>? remotes}) =>
      AppConfig(
        device: const DeviceSettings(deviceName: 'deck'),
        remotes: remotes ?? <Remote>[testRemote],
        games: games ?? const <Game>[testGame],
      );

  setUp(() {
    fake = FakeRemoteStorage();
    faulty = FaultyRemoteStorage(fake);
    opener = FakeRemoteOpener(faulty);
    journal = InMemoryOperationJournal();
    config = InMemoryConfigRepository(cfg());
    log = InMemoryOperationLog();
    coordinator = OperationCoordinator();
    wait = FakeWait();
    recovery = StartupRecovery(
      journal: journal,
      coordinator: coordinator,
      log: log,
      steps: <RecoveryStep>[
        PushRecovery(opener: opener, config: config, log: log, wait: wait.call),
      ],
    );
    fake.tree.createFolder(game);
  });

  Future<RecoveryOutcome> run({AppConfig? config}) async {
    final RecoveryReport r = await recovery.run(config ?? cfg());
    return r.byRecordId.values.single;
  }

  void putPartial() {
    fake.tree.createFolder(partial);
    fake.tree.createFolder(partial.child('d'));
    fake.tree.putFile(partial.child('d').child('f'), Uint8List(5));
  }

  void putFinal() {
    fake.tree.createFolder(finalP);
    fake.tree.putFile(finalP.child('f'), Uint8List(5));
  }

  group('cases of PU9.4', () {
    test('(a) the game is gone: dropped', () async {
      await journal.put(record());
      putPartial();
      expect(
        await run(config: cfg(games: const <Game>[])),
        RecoveryOutcome.dropped,
      );
      expect(journal.records, isEmpty);
      // It does not open the remote for a game that is gone.
      expect(opener.openCount, 0);
    });

    test('(a) the remote is gone: dropped', () async {
      await journal.put(record());
      expect(
        await run(config: cfg(remotes: const <Remote>[])),
        RecoveryOutcome.dropped,
      );
    });

    test('(a) the record names another remote than the game uses: that one is looked up', () async {
      await journal.put(record(remoteId: 'other'));
      expect(await run(), RecoveryOutcome.dropped);
    });

    test('(d) a partial is deleted', () async {
      await journal.put(record());
      putPartial();
      expect(await run(), RecoveryOutcome.cleaned);
      expect(fake.tree.exists(partial), isFalse);
      expect(journal.records, isEmpty);
      expect(opener.closeCount, 1);
    });

    test(
      '(d) a partial in the phase renaming, no final: deleted, not renamed',
      () async {
        await journal.put(record(phase: phaseRenaming));
        putPartial();
        expect(await run(), RecoveryOutcome.cleaned);
        expect(fake.tree.exists(partial), isFalse);
        expect(fake.tree.exists(finalP), isFalse);
        expect(faulty.callsOf(RemoteMethod.rename), isEmpty);
      },
    );

    test('(e) neither exists: dropped', () async {
      await journal.put(record());
      expect(await run(), RecoveryOutcome.dropped);
      expect(journal.records, isEmpty);
    });

    test('(c) only the final folder after the phase renaming: completed and recorded', () async {
      await journal.put(record(phase: phaseRenaming));
      putFinal();
      expect(await run(), RecoveryOutcome.completed);
      final Game g = config.current.games.single;
      expect(g.lastPush!.snapshot.folderName, snap);
      expect(journal.records, isEmpty);
      expect(fake.tree.exists(finalP.child('f')), isTrue);
    });

    test('(c) does not move an newer lastPush back', () async {
      final SnapshotName newer = SnapshotName.tryParse(
        '2025-04-01_00-00-00_deck',
      )!;
      await config.save(
        cfg(
          games: <Game>[
            testGame.copyWith(
              lastPush: LastPush(snapshot: newer, at: DateTime.utc(2025, 4)),
            ),
          ],
        ),
      );
      await journal.put(record(phase: phaseRenaming));
      putFinal();
      expect(await run(), RecoveryOutcome.completed);
      expect(config.current.games.single.lastPush!.snapshot, newer);
    });

    test(
      '(f) both exist after the rename began: nothing changes, attention',
      () async {
        await journal.put(record(phase: phaseRenaming));
        putPartial();
        putFinal();
        final Map<String, List<int>?> before = fake.tree.dump();
        expect(await run(), RecoveryOutcome.needsAttention);
        expect(fake.tree.dump(), before);
        expect(journal.records, hasLength(1));
        expect(
          (await log.read()).any((LogEntry e) => e.level == LogLevel.error),
          isTrue,
        );
      },
    );

    test('(g) the phase uploading and a final folder: the final stays, the partial goes', () async {
      await journal.put(record());
      putPartial();
      putFinal();
      expect(await run(), RecoveryOutcome.cleaned);
      expect(fake.tree.exists(finalP.child('f')), isTrue);
      expect(fake.tree.exists(partial), isFalse);
      expect(config.current.games.single.lastPush, isNull);
    });

    test('the phase uploading and only a final folder: it is not ours, dropped and untouched', () async {
      await journal.put(record());
      putFinal();
      expect(await run(), RecoveryOutcome.dropped);
      expect(fake.tree.exists(finalP.child('f')), isTrue);
      expect(config.current.games.single.lastPush, isNull);
    });

    test('a game folder that is gone counts as nothing there', () async {
      fake.tree.delete(game);
      await journal.put(record());
      expect(await run(), RecoveryOutcome.dropped);
    });

    test('an unusable record is dropped', () async {
      await journal.put(record(snapshot: 'not-a-snapshot'));
      expect(await run(), RecoveryOutcome.dropped);
      await journal.put(record(id: 'x', folder: '..'));
      expect(
        (await recovery.run(cfg())).byRecordId['x'],
        RecoveryOutcome.dropped,
      );
    });

    test('never deletes a snapshot other than its partial', () async {
      await journal.put(record());
      putPartial();
      final RelPath other = game.child('2025-02-01_12-00-00_laptop');
      fake.tree.createFolder(other);
      fake.tree.putFile(other.child('keep'), Uint8List(1));
      fake.tree.createFolder(game.child('.partial-2025-02-02_12-00-00_laptop'));
      await run();
      expect(fake.tree.exists(other.child('keep')), isTrue);
      expect(
        fake.tree.exists(game.child('.partial-2025-02-02_12-00-00_laptop')),
        isTrue,
      );
      expect(
        faulty.callsOf(RemoteMethod.delete).map((RecordedCall c) => c.path),
        <RelPath>[partial],
      );
    });
  });

  group('deferred', () {
    final Map<String, Object Function()> errors = <String, Object Function()>{
      'network': () => const StorageNetworkError('net'),
      'credentials': () => const StorageAuthFailed('no'),
      'password unavailable': () => const StorageAuthFailed(
        'no',
        reason: AuthFailedReason.passwordUnavailable,
      ),
      'trust': () => const StorageTrustRequired(
        'trust',
        problem: TrustProblem.plainHttpNotConfirmed,
      ),
      'access lost': () => const StorageAccessLost('lost'),
    };
    for (final MapEntry<String, Object Function()> e in errors.entries) {
      test('${e.key} on stat keeps the record', () async {
        await journal.put(record());
        putPartial();
        faulty.failOn(RemoteMethod.stat, error: e.value);
        expect(await run(), RecoveryOutcome.deferred);
        expect(journal.records, hasLength(1));
        expect(fake.tree.exists(partial), isTrue);
      });
    }

    test('a network error on delete keeps the record', () async {
      await journal.put(record());
      putPartial();
      faulty.failOn(
        RemoteMethod.delete,
        error: () => const StorageNetworkError('net'),
      );
      expect(await run(), RecoveryOutcome.deferred);
      expect(journal.records, hasLength(1));
    });

    test('a network error that goes away is repeated', () async {
      await journal.put(record());
      putPartial();
      faulty.failOn(
        RemoteMethod.stat,
        error: () => const StorageNetworkError('net'),
        first: 2,
      );
      expect(await run(), RecoveryOutcome.cleaned);
      expect(wait.delays, isNotEmpty);
    });

    test('an opener that throws keeps the record', () async {
      await journal.put(record());
      opener.openError = const StorageOtherError('bad address');
      expect(await run(), RecoveryOutcome.deferred);
      expect(journal.records, hasLength(1));
    });
  });

  group('the runner', () {
    test('an unknown kind stays and is logged', () async {
      await journal.put(record(kind: 'pull'));
      expect(await run(), RecoveryOutcome.deferred);
      expect(journal.records, hasLength(1));
      expect((await log.read()).single.operation, 'recovery');
    });

    test('a record whose game is busy is deferred and kept', () async {
      await journal.put(record());
      final OperationLease lease = coordinator.tryBegin(
        'g1',
        OperationKind.push,
      )!;
      expect(await run(), RecoveryOutcome.deferred);
      expect(journal.records, hasLength(1));
      lease.release();
    });

    test('the game is busy while recovery works and free after', () async {
      await journal.put(record());
      putPartial();
      bool busyDuring = false;
      faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before && coordinator.kindOf('g1') == OperationKind.push) {
          busyDuring = true;
        }
      };
      await run();
      expect(busyDuring, isTrue);
      expect(coordinator.busy, isEmpty);
    });

    test('two runs in a row: the second finds nothing', () async {
      await journal.put(record());
      putPartial();
      await run();
      final RecoveryReport second = await recovery.run(cfg());
      expect(second.byRecordId, isEmpty);
    });

    test('several records are all handled, oldest first', () async {
      await journal.put(record(id: 'a'));
      fake.tree.createFolder(game.child('.partial-2025-03-02_00-00-00_deck'));
      await journal.put(
        record(
          id: 'b',
          snapshot: '2025-03-02_00-00-00_deck',
        ).withFields(<String, String>{}),
      );
      final RecoveryReport r = await recovery.run(cfg());
      expect(r.byRecordId, <String, RecoveryOutcome>{
        'a': RecoveryOutcome.dropped,
        'b': RecoveryOutcome.cleaned,
      });
    });

    test('a step that throws is deferred and logged by type', () async {
      await journal.put(record());
      final StartupRecovery r = StartupRecovery(
        journal: journal,
        coordinator: coordinator,
        log: log,
        steps: <RecoveryStep>[_ThrowingStep()],
      );
      expect(
        (await r.run(cfg())).byRecordId.values.single,
        RecoveryOutcome.deferred,
      );
      expect(journal.records, hasLength(1));
      expect(coordinator.busy, isEmpty);
    });

    test(
      'a journal that cannot be read gives an empty report, no throw',
      () async {
        final StartupRecovery r = StartupRecovery(
          journal: _BrokenJournal(),
          coordinator: coordinator,
          log: log,
          steps: const <RecoveryStep>[],
        );
        expect((await r.run(cfg())).byRecordId, isEmpty);
      },
    );

    test(
      'one log entry per record with the outcome, and no label or locator',
      () async {
        await journal.put(record());
        putPartial();
        await run();
        final List<LogEntry> entries = (await log.read())
            .where((LogEntry e) => e.operation == 'push.recovery')
            .toList();
        expect(entries, hasLength(1));
        expect(entries.single.fields['outcome'], 'cleaned');
        expect(entries.single.fields['phase'], 'uploading');
        final String text = entries.single.toJson().toString();
        expect(text, isNot(contains('Zelda')));
        expect(text, isNot(contains('locator')));
      },
    );
  });
}

class _ThrowingStep implements RecoveryStep {
  @override
  String get kind => pushJournalKind;
  @override
  OperationKind get operation => OperationKind.push;
  @override
  Future<RecoveryOutcome> recover(
    JournalRecord record,
    AppConfig config,
  ) async => throw StateError('bug');
}

class _BrokenJournal extends InMemoryOperationJournal {
  @override
  Future<List<JournalRecord>> readAll() async => throw StateError('disk');
}
