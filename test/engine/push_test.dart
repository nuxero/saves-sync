import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/config_repository.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_journal.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/push_plan.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_tree.dart';
import '../fakes/faulty_remote_storage.dart';
import 'push_harness.dart';
import 'test_support.dart';

StorageNetworkError net() => const StorageNetworkError('net');
RelPath p(String s) => RelPath(s.split('/'));

T as<T extends PushResult>(PushResult r) {
  expect(r, isA<T>());
  return r as T;
}

void main() {
  late PushHarness h;
  setUp(() => h = PushHarness());

  group('the happy path', () {
    test('a snapshot with the same files, bytes and folders appears', () async {
      final PushSucceeded r = as<PushSucceeded>(await h.push());
      expect(r.snapshot.folderName, '2025-03-01_12-00-00_deck');
      expect(r.files, h.files.length);
      expect(
        r.bytes,
        h.files.values.fold<int>(0, (int a, Uint8List b) => a + b.length),
      );
      expect(r.recorded, isTrue);
      expect(h.remoteNames(), <String>['2025-03-01_12-00-00_deck']);
      final Map<String, List<int>> got = h.snapshotFiles(h.snapshotName);
      expect(got.keys, unorderedEquals(h.files.keys));
      for (final MapEntry<String, Uint8List> e in h.files.entries) {
        expect(got[e.key], e.value, reason: e.key);
      }
      // The empty folder is there too.
      expect(
        h.fake.tree.isDir(h.inGame(h.snapshotName).child('empty')),
        isTrue,
      );
    });

    test('nothing stays behind: no partial, no journal record', () async {
      await h.push();
      expect(
        h.remoteNames()!.where((String n) => n.startsWith('.partial-')),
        isEmpty,
      );
      expect(h.journal.records, isEmpty);
      expect(h.coordinator.busy, isEmpty);
    });

    test('the target folder is only read (R4.10)', () async {
      await h.push();
      expect(h.rec.writes, isEmpty);
      expect(h.rec.callsOf('walk'), hasLength(1));
      expect(h.rec.callsOf('compare'), hasLength(1));
      expect(h.folder.roots['target-locator']!.dump().keys, isNotEmpty);
    });

    test('the target is byte for byte the same afterwards', () async {
      final Map<String, List<int>?> before = h.folder.roots['target-locator']!
          .dump();
      await h.push();
      expect(h.folder.roots['target-locator']!.dump(), before);
    });

    test('a second push a second later is a second snapshot', () async {
      await h.push();
      h.now = h.now.add(const Duration(seconds: 1));
      await h.push();
      expect(h.remoteNames(), hasLength(2));
    });

    test(
      'the game folder is created on the first push and not the base path',
      () async {
        expect(h.remoteNames(), isNull);
        await h.push();
        expect(
          h.faulty.callsOf(RemoteMethod.createFolder).first.path,
          h.gameFolder,
        );
      },
    );

    test('an existing game folder is not created again', () async {
      h.fake.tree.createFolder(h.gameFolder);
      await h.push();
      expect(
        h.faulty
            .callsOf(RemoteMethod.createFolder)
            .where((RecordedCall c) => c.path == h.gameFolder),
        isEmpty,
      );
    });

    test('a game folder that another device made meanwhile is fine', () async {
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before &&
            c.method == RemoteMethod.createFolder &&
            c.path == h.gameFolder) {
          h.fake.tree.createFolder(h.gameFolder);
        }
      };
      as<PushSucceeded>(await h.push());
    });

    test('the last push is recorded in the config', () async {
      h.now = DateTime.utc(2025, 3, 1, 12, 0, 0);
      await h.push();
      final AppConfig c = await h.config.load();
      expect(
        c.games.single.lastPush!.snapshot.folderName,
        '2025-03-01_12-00-00_deck',
      );
      expect(c.games.single.lastPush!.at, h.now);
    });

    test('a push when the game was deleted meanwhile still succeeds', () async {
      await h.config.save(AppConfig(remotes: <Remote>[testRemote]));
      final PushSucceeded r = as<PushSucceeded>(await h.push());
      expect(r.recorded, isFalse);
      final List<LogEntry> log = await h.log.read();
      expect(log.any((LogEntry e) => e.level == LogLevel.warning), isTrue);
    });

    test('a config write that fails still leaves a successful push', () async {
      final _FailingConfig cfg = _FailingConfig();
      final PushHarness h2 = PushHarness();
      final PushService s = PushService(
        opener: h2.opener,
        target: h2.rec,
        config: cfg,
        journal: h2.journal,
        coordinator: h2.coordinator,
        log: h2.log,
        wait: h2.wait.call,
        now: () => h2.now,
      );
      final PushResult r = await s.start(h2.cfg, testGame.id).result;
      expect(as<PushSucceeded>(r).recorded, isFalse);
      expect(h2.remoteNames(), hasLength(1));
    });
  });

  group('order of the checks', () {
    test('an overlap stops before anything else is read or written', () async {
      h.folder.defaultRelation = FolderRelation.bInsideA;
      final PushRejected r = as<PushRejected>(await h.push());
      expect(r.error.kind, SyncErrorKind.foldersOverlap);
      expect(r.error.overlap, FolderRelation.bInsideA);
      expect(h.rec.calls, <String>['compare']);
      expect(h.faulty.calls, isEmpty);
      expect(h.opener.openCount, 0);
      expect(h.journal.writes, 0);
    });

    for (final FolderRelation rel in <FolderRelation>[
      FolderRelation.same,
      FolderRelation.aInsideB,
      FolderRelation.bInsideA,
      FolderRelation.unknown,
    ]) {
      test('${rel.name} is refused', () async {
        h.folder.defaultRelation = rel;
        final PushRejected r = as<PushRejected>(await h.push());
        expect(r.error.overlap, rel);
      });
    }

    test(
      'a compare that throws counts as unknown, so as overlapping',
      () async {
        h.folder.relations.clear();
        final PushHarness h2 = PushHarness();
        final PushService s = PushService(
          opener: h2.opener,
          target: _ThrowingCompare(h2.rec),
          config: h2.config,
          journal: h2.journal,
          coordinator: h2.coordinator,
          log: h2.log,
          wait: h2.wait.call,
        );
        final PushRejected r = as<PushRejected>(
          await s.start(h2.cfg, testGame.id).result,
        );
        expect(r.error.overlap, FolderRelation.unknown);
      },
    );

    test('a WebDAV remote skips the overlap check', () async {
      final PushHarness h2 = PushHarness(
        remote: const WebDavRemote(
          id: 'r1',
          name: 'NAS',
          url: 'https://nas.example/dav',
          username: 'me',
        ),
      );
      h2.folder.defaultRelation = FolderRelation.same;
      as<PushSucceeded>(await h2.push());
      expect(h2.rec.callsOf('compare'), isEmpty);
    });

    test('the game is missing', () async {
      final PushRejected r = as<PushRejected>(
        await h.service.start(h.cfg, 'nope').result,
      );
      expect(r.error.kind, SyncErrorKind.gameMissing);
      expect(h.rec.calls, isEmpty);
    });

    test('the remote is missing', () async {
      final PushRejected r = as<PushRejected>(
        await h.service
            .start(
              AppConfig(games: const <Game>[testGame], device: h.cfg.device),
              testGame.id,
            )
            .result,
      );
      expect(r.error.kind, SyncErrorKind.remoteMissing);
    });

    test('no device name', () async {
      final PushHarness h2 = PushHarness(deviceName: null);
      final PushRejected r = as<PushRejected>(await h2.push());
      expect(r.error.kind, SyncErrorKind.deviceNameMissing);
      expect(h2.rec.calls, isEmpty);
      expect(h2.faulty.calls, isEmpty);
    });

    test(
      'lost access to the target: accessLost, nothing written remotely',
      () async {
        h.folder.lostAccess.add('target-locator');
        final PushFailed r = as<PushFailed>(await h.push());
        expect(r.error.kind, SyncErrorKind.accessLost);
        expect(h.faulty.calls, isEmpty);
        expect(h.journal.writes, 0);
        expect(r.cleanup.state, PartialCleanupState.notCreated);
      },
    );

    test('an invalid saved remote is invalidRemote', () async {
      h.opener.openError = const StorageOtherError('bad address');
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.kind, SyncErrorKind.invalidRemote);
    });

    test('the scan comes before the first remote call', () async {
      final List<String> order = <String>[];
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before && order.isEmpty) {
          order.add('remote:${h.rec.calls.contains('walk')}');
        }
      };
      await h.push();
      expect(order, <String>['remote:true']);
    });

    test('a too large target fails before anything is written', () async {
      final PushHarness h2 = PushHarness(limits: const PushLimits(maxFiles: 2));
      final PushFailed r = as<PushFailed>(await h2.push());
      expect(r.error.kind, SyncErrorKind.tooLarge);
      expect(h2.faulty.calls, isEmpty);
    });

    test('the listing error ends the push with nothing written', () async {
      h.faulty.failOn(
        RemoteMethod.list,
        error: () => const StorageAuthFailed(
          'bad',
          reason: AuthFailedReason.credentials,
        ),
      );
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.kind, SyncErrorKind.wrongCredentials);
      expect(h.journal.writes, 0);
      expect(h.faulty.callsOf(RemoteMethod.createFolder), isEmpty);
    });
  });

  group('warnings', () {
    test('an empty target asks, a confirmed one pushes', () async {
      final PushHarness e = _emptyTarget();
      final PushNeedsConfirmation n = as<PushNeedsConfirmation>(await e.push());
      expect(n.warnings.single, isA<EmptyTargetWarning>());
      expect(e.faulty.callsOf(RemoteMethod.createFolder), isEmpty);
      expect(e.journal.writes, 0);
      expect(e.coordinator.busy, isEmpty);

      final PushSucceeded r = as<PushSucceeded>(
        await e.push(confirmed: <PushWarningKind>{PushWarningKind.emptyTarget}),
      );
      expect(r.files, 0);
      expect(e.remoteNames(), <String>[e.snapshotName]);
    });

    test('a target with only empty folders counts as empty', () async {
      final PushHarness e = _emptyTarget(withFolders: true);
      expect(
        as<PushNeedsConfirmation>(await e.push()).warnings.single,
        isA<EmptyTargetWarning>(),
      );
      as<PushSucceeded>(
        await e.push(confirmed: <PushWarningKind>{PushWarningKind.emptyTarget}),
      );
      expect(
        e.fake.tree.isDir(e.inGame(e.snapshotName).child('a').child('b')),
        isTrue,
      );
    });

    test('a newer snapshot on the remote raises the clock warning', () async {
      h.fake.tree.createFolder(h.gameFolder);
      h.fake.tree.createFolder(h.inGame('2025-03-01_12-00-01_laptop'));
      final PushNeedsConfirmation n = as<PushNeedsConfirmation>(await h.push());
      final ClockBehindWarning w = n.warnings.single as ClockBehindWarning;
      expect(w.newest.folderName, '2025-03-01_12-00-01_laptop');
      expect(w.pushTime, h.now);
      expect(h.journal.writes, 0);
      as<PushSucceeded>(
        await h.push(confirmed: <PushWarningKind>{PushWarningKind.clockBehind}),
      );
      expect(h.remoteNames(), hasLength(2));
    });

    test('an equal timestamp from another device is no warning', () async {
      h.fake.tree.createFolder(h.gameFolder);
      h.fake.tree.createFolder(h.inGame('2025-03-01_12-00-00_laptop'));
      as<PushSucceeded>(await h.push());
    });

    test('an older snapshot is no warning', () async {
      h.fake.tree.createFolder(h.gameFolder);
      h.fake.tree.createFolder(h.inGame('2025-02-01_12-00-00_laptop'));
      as<PushSucceeded>(await h.push());
    });

    test('a partial or a look-alike that is newer is no warning', () async {
      h.fake.tree.createFolder(h.gameFolder);
      h.fake.tree.createFolder(h.inGame('.partial-2030-01-01_00-00-00_laptop'));
      h.fake.tree.createFolder(h.inGame('2030-02-30_00-00-00_laptop'));
      as<PushSucceeded>(await h.push());
    });

    test('both warnings come together', () async {
      final PushHarness e = _emptyTarget();
      e.fake.tree.createFolder(e.gameFolder);
      e.fake.tree.createFolder(e.inGame('2025-03-01_12-00-01_laptop'));
      final PushNeedsConfirmation n = as<PushNeedsConfirmation>(await e.push());
      expect(n.warnings.map((PushWarning w) => w.kind), <PushWarningKind>[
        PushWarningKind.emptyTarget,
        PushWarningKind.clockBehind,
      ]);
      // Confirming one of them is not enough.
      as<PushNeedsConfirmation>(
        await e.push(confirmed: <PushWarningKind>{PushWarningKind.emptyTarget}),
      );
      as<PushSucceeded>(
        await e.push(
          confirmed: <PushWarningKind>{
            PushWarningKind.emptyTarget,
            PushWarningKind.clockBehind,
          },
        ),
      );
    });

    test('confirmed kinds that do not apply are ignored', () async {
      as<PushSucceeded>(
        await h.push(
          confirmed: <PushWarningKind>{
            PushWarningKind.emptyTarget,
            PushWarningKind.clockBehind,
          },
        ),
      );
    });

    test('the confirmation is logged without a label', () async {
      final PushHarness e = _emptyTarget();
      await e.push();
      final LogEntry entry = (await e.log.read()).firstWhere(
        (LogEntry l) => l.operation == 'push.confirm',
      );
      expect(entry.fields['warnings'], 'emptyTarget');
      expect(entry.toJson().toString(), isNot(contains('Zelda')));
    });
  });

  group('collisions', () {
    test('a snapshot with the same name fails and is not touched', () async {
      h.fake.tree.createFolder(h.gameFolder);
      h.fake.tree.createFolder(h.inGame(h.snapshotName));
      h.fake.tree.putFile(
        h.inGame(h.snapshotName).child('keep.sav'),
        Uint8List.fromList(<int>[1]),
      );
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.kind, SyncErrorKind.snapshotExists);
      expect(r.cleanup.state, PartialCleanupState.notCreated);
      expect(
        h.fake.tree.read(h.inGame(h.snapshotName).child('keep.sav')),
        <int>[1],
      );
      expect(h.journal.writes, 0);
      expect(h.faulty.callsOf(RemoteMethod.delete), isEmpty);
    });

    test('a collision is reported before a warning is asked', () async {
      final PushHarness e = _emptyTarget();
      e.fake.tree.createFolder(e.gameFolder);
      e.fake.tree.createFolder(e.inGame(e.snapshotName));
      as<PushFailed>(await e.push());
    });

    test(
      'a partial with the same name is not ours and is not deleted',
      () async {
        h.fake.tree.createFolder(h.gameFolder);
        final RelPath other = h.inGame('.partial-${h.snapshotName}');
        h.fake.tree.createFolder(other);
        h.fake.tree.putFile(other.child('theirs.bin'), Uint8List(3));
        final PushFailed r = as<PushFailed>(await h.push());
        expect(r.error.kind, SyncErrorKind.snapshotExists);
        expect(r.cleanup.state, PartialCleanupState.notCreated);
        expect(h.fake.tree.exists(other.child('theirs.bin')), isTrue);
        expect(h.faulty.callsOf(RemoteMethod.delete), isEmpty);
        expect(h.journal.records, isEmpty);
      },
    );

    test(
      'a final folder that appears before the rename fails and cleans up',
      () async {
        h.faulty.onCall = (RecordedCall c, {required bool before}) {
          if (before &&
              c.method == RemoteMethod.rename &&
              !h.fake.tree.exists(h.inGame(h.snapshotName))) {
            h.fake.tree.createFolder(h.inGame(h.snapshotName));
          }
        };
        final PushFailed r = as<PushFailed>(await h.push());
        expect(r.error.kind, SyncErrorKind.snapshotExists);
        expect(r.cleanup.state, PartialCleanupState.deleted);
        expect(h.remoteNames(), <String>[h.snapshotName]);
        expect(h.fake.tree.list(h.inGame(h.snapshotName)), isEmpty);
      },
    );
  });

  group('failure and cleanup', () {
    test('an upload error deletes the partial and reports it', () async {
      h.faulty.failOn(
        RemoteMethod.upload,
        path: h
            .inGame('.partial-${h.snapshotName}')
            .child('slots')
            .child('one.sav'),
        error: () => const StorageOtherError('disk full'),
      );
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.message, 'disk full');
      expect(r.cleanup.state, PartialCleanupState.deleted);
      expect(h.remoteNames(), isEmpty);
      expect(h.journal.records, isEmpty);
      expect(h.coordinator.busy, isEmpty);
    });

    test(
      'a failure after some uploads, at each remote call, leaves no partial',
      () async {
        // Count the calls of a clean push, then fail each call once.
        final PushHarness clean = PushHarness();
        await clean.push();
        final int n = clean.faulty.calls.length;
        expect(n, greaterThan(10));
        for (int k = 1; k <= n; k++) {
          final PushHarness f = PushHarness();
          int seen = 0;
          f.faulty.onCall = (RecordedCall c, {required bool before}) {
            if (before) seen++;
          };
          // Fail the k-th call with a non-network error so nothing is repeated.
          final RecordedCall target = clean.faulty.calls[k - 1];
          f.faulty.failOn(
            target.method,
            path: target.path,
            error: () => const StorageOtherError('boom'),
            first: 1,
          );
          final PushResult r = await f.push();
          final bool cleanupCall =
              target.method == RemoteMethod.list && target.path == f.gameFolder;
          if (r is PushSucceeded) {
            // Only a call whose failure the push tolerates may succeed.
            expect(
              <RemoteMethod>[
                    RemoteMethod.stat,
                    RemoteMethod.createFolder,
                  ].contains(target.method) ||
                  cleanupCall,
              isTrue,
              reason: 'call $k $target',
            );
          }
          expect(
            f.remoteNames()?.where((String x) => x.startsWith('.partial-')) ??
                const <String>[],
            isEmpty,
            reason: 'partial left after failing call $k $target',
          );
          expect(
            f.journal.records,
            isEmpty,
            reason: 'journal after call $k $target',
          );
          expect(f.coordinator.busy, isEmpty);
          expect(seen, greaterThan(0));
        }
      },
    );

    test('a cleanup that fails keeps the journal record and says so', () async {
      h.faulty.failOn(
        RemoteMethod.upload,
        error: () => const StorageOtherError('disk full'),
      );
      h.faulty.failOn(RemoteMethod.delete, error: net);
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.cleanup.state, PartialCleanupState.failed);
      expect(r.cleanup.error!.kind, SyncErrorKind.network);
      expect(h.journal.records, hasLength(1));
      expect(h.journal.records.values.single.fields['phase'], 'uploading');
      expect(h.remoteNames()!.single, startsWith('.partial-'));
    });

    test('the journal record is there while the push writes and gone after', () async {
      final List<String> phases = <String>[];
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before &&
            (c.method == RemoteMethod.rename ||
                c.method == RemoteMethod.createFolder)) {
          phases.add(
            '${c.method.name}:${h.journal.records.values.map((JournalRecord r) => r.fields['phase']).join()}',
          );
        }
      };
      await h.push();
      expect(phases.first, startsWith('createFolder:uploading'));
      expect(phases.last, 'rename:renaming');
      expect(h.journal.records, isEmpty);
    });

    test(
      'the journal record holds ids and the snapshot, no label or locator',
      () async {
        JournalRecord? seen;
        h.faulty.onCall = (RecordedCall c, {required bool before}) {
          if (before && c.method == RemoteMethod.rename) {
            seen = h.journal.records.values.single;
          }
        };
        await h.push();
        final String text = seen!.toJson().toString();
        expect(text, contains('r1'));
        expect(text, contains(h.snapshotName));
        expect(text, isNot(contains('Zelda')));
        expect(text, isNot(contains('locator')));
      },
    );

    test(
      'a journal that cannot be written stops before the remote is touched',
      () async {
        h.journal.failNextWrite = StateError('disk');
        final PushFailed r = as<PushFailed>(await h.push());
        expect(r.error, SyncError.journalUnavailable);
        expect(h.faulty.callsOf(RemoteMethod.createFolder), isEmpty);
        expect(h.remoteNames(), isNull);
      },
    );

    test('a journal update that fails before the rename fails the push and cleans up', () async {
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before &&
            c.method == RemoteMethod.list &&
            c.path.segments.length == 3) {
          // The check is done when the last verify list starts; fail the next write.
        }
      };
      h.journal.failNextWrite = null;
      bool armed = false;
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before &&
            c.method == RemoteMethod.list &&
            c.path.segments.length > 1 &&
            !armed) {
          armed = true;
          h.journal.failNextWrite = StateError('disk');
        }
      };
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error, SyncError.journalUnavailable);
      expect(r.cleanup.state, PartialCleanupState.deleted);
      expect(h.faulty.callsOf(RemoteMethod.rename), isEmpty);
    });

    test('a verify failure does not rename', () async {
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (!before &&
            c.method == RemoteMethod.upload &&
            c.path.name == 'one.sav') {
          h.fake.tree.delete(c.path);
        }
      };
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.kind, SyncErrorKind.verifyFailed);
      expect(h.faulty.callsOf(RemoteMethod.rename), isEmpty);
      expect(r.cleanup.state, PartialCleanupState.deleted);
      expect(h.remoteNames(), isEmpty);
    });

    test('a file that changes during the push is sourceChanged', () async {
      h.folder.roots['target-locator']!.putFile(
        p('profile.sav'),
        Uint8List(1000),
      );
      h.faulty.onCall = (RecordedCall c, {required bool before}) {
        if (before &&
            c.method == RemoteMethod.upload &&
            c.path.name == 'profile.sav') {
          h.folder.roots['target-locator']!.putFile(
            p('profile.sav'),
            Uint8List(10),
          );
        }
      };
      final PushFailed r = as<PushFailed>(await h.push());
      expect(r.error.kind, SyncErrorKind.sourceChanged);
      expect(r.cleanup.state, PartialCleanupState.deleted);
    });

    test('network errors are repeated and the push succeeds', () async {
      h.faulty.failOn(RemoteMethod.upload, error: net, first: 2);
      h.faulty.failOn(RemoteMethod.createFolder, error: net, first: 1);
      h.faulty.failOn(RemoteMethod.list, error: net, first: 1);
      as<PushSucceeded>(await h.push());
      expect(h.wait.delays, isNotEmpty);
      expect(
        h.snapshotFiles(h.snapshotName).keys,
        unorderedEquals(h.files.keys),
      );
    });

    test('a rename whose reply is lost is decided by stat', () async {
      final _LostRenameReply lost = _LostRenameReply(h.fake);
      h.opener.storage = lost;
      as<PushSucceeded>(await h.push());
      expect(h.remoteNames(), <String>[h.snapshotName]);
    });
  });

  group('cancel', () {
    test('before anything is written: nothing to clean', () async {
      final Gate g = h.faulty.hold(RemoteMethod.list);
      final OperationRun<PushResult> run = h.start();
      await g.waitForArrivals(1);
      run.cancel();
      final PushCancelled r = as<PushCancelled>(await run.result);
      expect(r.cleanup.state, PartialCleanupState.notCreated);
      expect(h.journal.writes, 0);
      expect(h.remoteNames(), isNull);
    });

    test('during the scan', () async {
      final CancelToken pre = CancelToken();
      final OperationRun<PushResult> run = h.start();
      run.cancel();
      pre.cancel();
      final PushResult r = await run.result;
      expect(r, isA<PushCancelled>());
      expect(
        (r as PushCancelled).cleanup.state,
        PartialCleanupState.notCreated,
      );
      expect(h.faulty.callsOf(RemoteMethod.createFolder), isEmpty);
    });

    test(
      'during an upload: the partial is deleted and the phase says so',
      () async {
        final Gate g = h.faulty.hold(
          RemoteMethod.upload,
          path: h
              .inGame('.partial-${h.snapshotName}')
              .child('slots')
              .child('one.sav'),
        );
        final OperationRun<PushResult> run = h.start();
        final List<OperationPhase> phases = <OperationPhase>[];
        run.progress.listen((OperationProgress p) => phases.add(p.phase));
        await g.waitForArrivals(1);
        run.cancel();
        final PushCancelled r = as<PushCancelled>(await run.result);
        expect(r.cleanup.state, PartialCleanupState.deleted);
        expect(h.remoteNames(), isEmpty);
        expect(h.journal.records, isEmpty);
        expect(phases, contains(OperationPhase.cleaningUp));
        expect(g.sawCancelledToken, isTrue);
        expect(h.coordinator.busy, isEmpty);
      },
    );

    test(
      'the cleanup after a cancel is not stopped by the cancelled token',
      () async {
        final Gate g = h.faulty.hold(
          RemoteMethod.upload,
          path: h.inGame('.partial-${h.snapshotName}').child('profile.sav'),
        );
        final OperationRun<PushResult> run = h.start();
        await g.waitForArrivals(1);
        run.cancel();
        await run.result;
        expect(h.faulty.callsOf(RemoteMethod.delete), hasLength(1));
      },
    );

    test('a cancel whose cleanup fails says so and keeps the record', () async {
      final Gate g = h.faulty.hold(
        RemoteMethod.upload,
        path: h.inGame('.partial-${h.snapshotName}').child('profile.sav'),
      );
      h.faulty.failOn(RemoteMethod.delete, error: net);
      final OperationRun<PushResult> run = h.start();
      await g.waitForArrivals(1);
      run.cancel();
      final PushCancelled r = as<PushCancelled>(await run.result);
      expect(r.cleanup.state, PartialCleanupState.failed);
      expect(h.journal.records, hasLength(1));
    });

    test(
      'at every remote call: cancelled or finished, and never a partial left',
      () async {
        final PushHarness clean = PushHarness();
        await clean.push();
        final int n = clean.faulty.calls.length;
        for (int k = 1; k <= n; k++) {
          final PushHarness f = PushHarness();
          int seen = 0;
          late OperationRun<PushResult> run;
          f.faulty.onCall = (RecordedCall c, {required bool before}) {
            if (before && ++seen == k) run.cancel();
          };
          run = f.start();
          final PushResult r = await run.result;
          expect(
            r,
            anyOf(
              isA<PushCancelled>(),
              isA<PushSucceeded>(),
              isA<PushFailed>(),
            ),
            reason: 'call $k',
          );
          expect(
            f.remoteNames()?.where((String x) => x.startsWith('.partial-')) ??
                const <String>[],
            isEmpty,
            reason: 'partial after cancel at call $k',
          );
          expect(
            f.journal.records,
            isEmpty,
            reason: 'journal after cancel at call $k',
          );
          if (r is PushSucceeded) {
            expect(f.remoteNames(), <String>[f.snapshotName]);
          } else {
            expect(
              f.remoteNames()?.where((String x) => !x.startsWith('.')) ??
                  const <String>[],
              isEmpty,
              reason: 'snapshot after cancel at call $k',
            );
          }
        }
      },
    );

    test('a cancel once the rename was sent is too late: success', () async {
      final Gate g = h.faulty.hold(RemoteMethod.rename, honorCancel: false);
      final OperationRun<PushResult> run = h.start();
      await g.waitForArrivals(1);
      run.cancel();
      g.open();
      as<PushSucceeded>(await run.result);
      expect(h.remoteNames(), <String>[h.snapshotName]);
      expect(g.tokens.single, isNull);
    });

    test('cancel after the result does nothing', () async {
      final OperationRun<PushResult> run = h.start();
      as<PushSucceeded>(await run.result);
      run.cancel();
    });
  });

  group('one operation at a time', () {
    test('a second start on the same game is rejected as busy', () async {
      final Gate g = h.faulty.hold(RemoteMethod.list);
      final OperationRun<PushResult> first = h.start();
      await g.waitForArrivals(1);
      final PushRejected r = as<PushRejected>(await h.push());
      expect(r.error.kind, SyncErrorKind.operationBusy);
      expect(h.coordinator.kindOf(testGame.id), OperationKind.push);
      g.open();
      as<PushSucceeded>(await first.result);
      expect(h.coordinator.busy, isEmpty);
      as<PushFailed>(await h.push()); // the name exists now: same second
    });

    test('the lease is released after every kind of result', () async {
      as<PushSucceeded>(await h.push());
      h.now = h.now.add(const Duration(seconds: 1));
      h.folder.lostAccess.add('target-locator');
      as<PushFailed>(await h.push());
      expect(h.coordinator.busy, isEmpty);
    });
  });

  group('progress', () {
    test(
      'totals are known from the scan and the phases run in order',
      () async {
        final OperationRun<PushResult> run = h.start();
        final List<OperationProgress> seen = <OperationProgress>[];
        run.progress.listen(seen.add);
        await run.result;
        await Future<void>.delayed(Duration.zero);
        final List<OperationPhase> phases = <OperationPhase>[];
        for (final OperationProgress p in seen) {
          if (phases.isEmpty || phases.last != p.phase) phases.add(p.phase);
        }
        expect(phases, <OperationPhase>[
          OperationPhase.scanning,
          OperationPhase.preparing,
          OperationPhase.uploading,
          OperationPhase.verifying,
          OperationPhase.finishing,
        ]);
        final int bytes = h.files.values.fold<int>(
          0,
          (int a, Uint8List b) => a + b.length,
        );
        for (final OperationProgress p in seen.where(
          (OperationProgress p) => p.phase != OperationPhase.scanning,
        )) {
          expect(p.filesTotal, h.files.length);
          expect(p.bytesTotal, bytes);
        }
        expect(run.latest.filesDone, h.files.length);
        expect(run.latest.bytesDone, bytes);
      },
    );

    test('at most 3 uploads run at once', () async {
      await h.push();
      expect(h.faulty.maxInFlight, lessThanOrEqualTo(3));
    });
  });

  group('log', () {
    test(
      'a push writes a start and an end entry without names or labels',
      () async {
        await h.push();
        final List<LogEntry> pushes = (await h.log.read())
            .where((LogEntry e) => e.operation == 'push')
            .toList();
        expect(pushes, hasLength(2));
        expect(
          pushes.map((LogEntry e) => e.level),
          everyElement(LogLevel.info),
        );
        final String all = pushes
            .map((LogEntry e) => '${e.message} ${e.fields}')
            .join();
        expect(all, isNot(contains('Zelda')));
        expect(all, isNot(contains('locator')));
        expect(all, isNot(contains('slots')));
        expect(all, isNot(contains('profile')));
        expect(pushes.first.fields['files'], '${h.files.length}');
      },
    );

    test('a failure logs the kind and the error type at error level', () async {
      h.faulty.failOn(
        RemoteMethod.upload,
        error: () => const StorageOtherError('disk full'),
      );
      await h.push();
      final LogEntry e = (await h.log.read()).firstWhere(
        (LogEntry l) => l.operation == 'push' && l.level == LogLevel.error,
      );
      expect(e.fields['kind'], 'other');
      expect(e.fields['error'], 'StorageOtherError');
      expect(e.fields['cleanup'], 'deleted');
    });

    test('a cancel is a warning', () async {
      final OperationRun<PushResult> run = h.start();
      run.cancel();
      await run.result;
      expect(
        (await h.log.read()).any(
          (LogEntry l) => l.operation == 'push' && l.level == LogLevel.warning,
        ),
        isTrue,
      );
    });

    test('repeats are logged by the retry helper', () async {
      h.faulty.failOn(RemoteMethod.upload, error: net, first: 1);
      await h.push();
      expect(
        (await h.log.read()).any(
          (LogEntry l) =>
              l.operation == 'engine.retry' && l.fields['op'] == 'push.upload',
        ),
        isTrue,
      );
    });
  });

  test(
    'an unexpected exception becomes a failed result, not an error',
    () async {
      final PushHarness h2 = PushHarness();
      final PushService s = PushService(
        opener: h2.opener,
        target: _ExplodingReader(h2.rec),
        config: h2.config,
        journal: h2.journal,
        coordinator: h2.coordinator,
        log: h2.log,
        wait: h2.wait.call,
      );
      final PushFailed r = as<PushFailed>(
        await s.start(h2.cfg, testGame.id).result,
      );
      expect(r.error.kind, SyncErrorKind.other);
      expect(r.error.message, SyncError.otherMessage);
      expect(h2.coordinator.busy, isEmpty);
    },
  );
}

PushHarness _emptyTarget({bool withFolders = false}) {
  final PushHarness e = PushHarness(smallTarget: false);
  e.folder.roots.putIfAbsent('target-locator', _newTree);
  if (withFolders) {
    final t = e.folder.roots['target-locator']!;
    t.createFolder(p('a'));
    t.createFolder(p('a/b'));
  }
  return e;
}

FakeTree _newTree() => FakeTree();

class _FailingConfig implements ConfigRepository {
  @override
  Future<AppConfig> load() async => AppConfig.empty;
  @override
  Future<void> save(AppConfig config) async => throw StateError('disk');
  @override
  Future<AppConfig> update(
    AppConfig Function(AppConfig current) change,
  ) async => throw StateError('disk');
}

class _ThrowingCompare extends _Delegating {
  _ThrowingCompare(super.inner);
  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) =>
      throw StateError('no');
}

class _ExplodingReader extends _Delegating {
  _ExplodingReader(super.inner);
  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) =>
      throw StateError('bug');
}

class _Delegating implements FolderReader {
  _Delegating(this.inner);
  final FolderReader inner;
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
  Stream<List<int>> openRead(FolderRef r, RelPath f) => inner.openRead(r, f);
  @override
  Future<FolderEntry?> stat(FolderRef r, RelPath p) => inner.stat(r, p);
  @override
  Future<int?> freeSpace(FolderRef r) => inner.freeSpace(r);
  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) =>
      inner.compare(a, b);
}

/// The first `rename` works but its reply is lost.
class _LostRenameReply extends FaultyRemoteStorage {
  _LostRenameReply(super.inner);
  bool lost = false;
  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) async {
    await super.rename(from, to, cancel: cancel);
    if (!lost) {
      lost = true;
      throw const StorageNetworkError('reply lost');
    }
  }
}
