import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/operation_journal.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/recovery.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/fake_tree.dart';
import '../fakes/faulty_remote_storage.dart';
import 'push_harness.dart';
import 'test_support.dart';

/// The state of the world at one moment of a push: what a killed app leaves
/// behind (spec `push`, design 12.2).
final class _Moment {
  _Moment(
    this.index,
    this.call,
    this.before,
    this.tree,
    this.records,
    this.config,
  );
  final int index;
  final RecordedCall call;
  final bool before;
  final FakeTree tree;
  final Map<String, JournalRecord> records;
  final AppConfig config;

  @override
  String toString() => '#$index ${before ? 'before' : 'after'} $call';
}

final RelPath game = RelPath(<String>[testGameFolder]);
const String oldSnapshot = '2025-02-01_10-00-00_laptop';

/// Runs a push and captures the moment before and after every remote call.
Future<(PushHarness, List<_Moment>)> _capture({
  void Function(PushHarness)? setup,
}) async {
  final PushHarness h = PushHarness();
  // An older snapshot that must never be touched.
  h.fake.tree.createFolder(game);
  h.fake.tree.createFolder(game.child(oldSnapshot));
  h.fake.tree.putFile(
    game.child(oldSnapshot).child('old.sav'),
    Uint8List.fromList(<int>[9, 9]),
  );
  setup?.call(h);
  final List<_Moment> moments = <_Moment>[];
  int i = 0;
  h.faulty.onCall = (RecordedCall c, {required bool before}) {
    moments.add(
      _Moment(
        i++,
        c,
        before,
        h.fake.tree.clone(),
        Map<String, JournalRecord>.of(h.journal.records),
        h.config.current,
      ),
    );
  };
  await h.push();
  return (h, moments);
}

/// A fresh world at [m], and a recovery for it.
({
  FakeRemoteStorage remote,
  InMemoryOperationJournal journal,
  InMemoryConfigRepository config,
  StartupRecovery recovery,
  FaultyRemoteStorage faulty,
})
_restart(_Moment m, {Object Function()? remoteError}) {
  final FakeRemoteStorage remote = FakeRemoteStorage(tree: m.tree.clone());
  final FaultyRemoteStorage faulty = FaultyRemoteStorage(remote);
  if (remoteError != null) {
    for (final RemoteMethod method in RemoteMethod.values) {
      faulty.failOn(method, error: remoteError);
    }
  }
  final InMemoryOperationJournal journal = InMemoryOperationJournal()
    ..records.addAll(m.records);
  final InMemoryConfigRepository config = InMemoryConfigRepository(m.config);
  final InMemoryOperationLog log = InMemoryOperationLog();
  return (
    remote: remote,
    journal: journal,
    config: config,
    faulty: faulty,
    recovery: StartupRecovery(
      journal: journal,
      coordinator: OperationCoordinator(),
      log: log,
      steps: <RecoveryStep>[
        PushRecovery(
          opener: FakeRemoteOpener(faulty),
          config: config,
          log: log,
          wait: FakeWait().call,
        ),
      ],
    ),
  );
}

void main() {
  for (final (String, void Function(PushHarness)?) scenario
      in <(String, void Function(PushHarness)?)>[
        ('a push that works', null),
        (
          'a push that fails at the third upload and cleans up',
          (PushHarness h) => h.faulty.failOn(
            RemoteMethod.upload,
            error: () => const StorageOtherError('disk full'),
            onAttempts: <int>{3},
          ),
        ),
      ]) {
    group('kill at every remote call: ${scenario.$1}', () {
      late PushHarness h;
      late List<_Moment> moments;
      late int renameBegins;

      setUpAll(() async {
        final (PushHarness, List<_Moment>) c = await _capture(
          setup: scenario.$2,
        );
        h = c.$1;
        moments = c.$2;
        renameBegins = moments.indexWhere(
          (_Moment m) => m.call.method == RemoteMethod.rename && m.before,
        );
      });

      test('there are many moments to kill at', () {
        expect(moments.length, greaterThan(20));
      });

      test('after recovery: old snapshots untouched, no partial, no record, consistent lastPush', () async {
        for (final _Moment m in moments) {
          final w = _restart(m);
          final RecoveryReport report = await w.recovery.run(m.config);
          final String why = '$m';

          // 1. Older snapshots are exactly as they were.
          expect(
            w.remote.tree.read(game.child(oldSnapshot).child('old.sav')),
            <int>[9, 9],
            reason: why,
          );

          // 2. No partial is left, whatever the moment was.
          final List<String> names = w.remote.tree.exists(game)
              ? w.remote.tree
                    .list(game)
                    .map(((String, bool, int?) e) => e.$1)
                    .toList()
              : <String>[];
          expect(
            names.where((String n) => n.startsWith('.partial-')),
            isEmpty,
            reason: why,
          );

          // 3. A final folder exists only when the rename had begun, and then
          //    it holds exactly the files that were pushed.
          final bool hasFinal = names.contains(h.snapshotName);
          if (hasFinal) {
            expect(
              m.index >= renameBegins,
              isTrue,
              reason: 'final folder too early at $why',
            );
            final Map<String, List<int>> got = <String, List<int>>{
              for (final MapEntry<String, List<int>?> e
                  in w.remote.tree.dump().entries)
                if (e.value != null &&
                    e.key.startsWith('$testGameFolder/${h.snapshotName}/'))
                  e.key.substring('$testGameFolder/${h.snapshotName}/'.length):
                      e.value!,
            };
            expect(got.keys, unorderedEquals(h.files.keys), reason: why);
            for (final MapEntry<String, Uint8List> f in h.files.entries) {
              expect(got[f.key], f.value, reason: '${f.key} at $why');
            }
          }

          // 4. The journal is empty.
          expect(w.journal.records, isEmpty, reason: why);
          expect(
            report.byRecordId.values.every(
              (RecoveryOutcome o) =>
                  o != RecoveryOutcome.deferred &&
                  o != RecoveryOutcome.needsAttention,
            ),
            isTrue,
            reason: why,
          );

          // 5. lastPush is set if and only if the final folder exists.
          final bool recorded = w.config.current.games.single.lastPush != null;
          expect(recorded, hasFinal, reason: 'lastPush at $why');
        }
      });

      test(
        'a remote that stays unreachable: the record stays and nothing changes',
        () async {
          int withRecord = 0;
          for (final _Moment m in moments) {
            final w = _restart(
              m,
              remoteError: () => const StorageNetworkError('net'),
            );
            final RecoveryReport report = await w.recovery.run(m.config);
            expect(w.remote.tree.dump(), m.tree.dump(), reason: '$m');
            expect(
              w.journal.records.keys.toSet(),
              m.records.keys.toSet(),
              reason: '$m',
            );
            if (m.records.isNotEmpty) {
              withRecord++;
              expect(
                report.byRecordId.values.single,
                RecoveryOutcome.deferred,
                reason: '$m',
              );
            } else {
              expect(report.byRecordId, isEmpty);
            }
          }
          expect(withRecord, greaterThan(10));
        },
      );

      test('a second recovery changes nothing', () async {
        for (final _Moment m in moments) {
          final w = _restart(m);
          await w.recovery.run(m.config);
          final Map<String, List<int>?> after = w.remote.tree.dump();
          final AppConfig cfg = w.config.current;
          final RecoveryReport second = await w.recovery.run(cfg);
          expect(second.byRecordId, isEmpty, reason: '$m');
          expect(w.remote.tree.dump(), after, reason: '$m');
        }
      });
    });
  }

  test('what the remote holds at each kind of moment matches design section 7', () async {
    final (PushHarness, List<_Moment>) c = await _capture();
    final PushHarness h = c.$1;
    final List<_Moment> moments = c.$2;
    final RelPath partial = game.child('.partial-${h.snapshotName}');
    final RelPath fin = game.child(h.snapshotName);
    for (final _Moment m in moments) {
      final bool hasPartial = m.tree.exists(partial);
      final bool hasFinal = m.tree.exists(fin);
      // Never both, with a push that works (atomic move).
      expect(hasPartial && hasFinal, isFalse, reason: '$m');
      // A partial always has a journal record behind it.
      if (hasPartial) expect(m.records, isNotEmpty, reason: '$m');
      // A final folder is always complete: the fake's rename is atomic, and the
      // push never writes into a final folder.
      if (hasFinal) {
        expect(
          m.tree
              .dump()
              .keys
              .where(
                (String k) =>
                    k.startsWith('$testGameFolder/${h.snapshotName}/'),
              )
              .length,
          greaterThanOrEqualTo(h.files.length),
          reason: '$m',
        );
      }
    }
  });
}
