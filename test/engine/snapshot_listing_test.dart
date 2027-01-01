import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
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
  late FakeRemoteOpener opener;
  late InMemoryOperationLog log;
  late FakeWait wait;
  late SnapshotListing listing;
  final RelPath game = RelPath(<String>[testGameFolder]);

  setUp(() {
    fake = FakeRemoteStorage();
    s = FaultyRemoteStorage(fake);
    opener = FakeRemoteOpener(s);
    log = InMemoryOperationLog();
    wait = FakeWait();
    listing = makeListing(opener, log, wait: wait);
  });

  Future<void> threeSnapshots() async {
    await mkdirs(fake, game);
    await putSnapshot(
      fake,
      game,
      '2025-01-10_10-00-00_laptop',
      files: <SnapFile>[('a.dat', 10)],
    );
    await putSnapshot(
      fake,
      game,
      '2025-01-12_10-00-00_laptop',
      files: <SnapFile>[('a.dat', 20), ('sub/b.dat', 5)],
    );
    await putSnapshot(fake, game, '2025-01-11_10-00-00_phone');
    await mkdirs(fake, game.child('.partial-2025-01-13_10-00-00_laptop'));
    await putFile(fake, game.child('notes.txt'), 1);
  }

  Future<SnapshotListResult> list({CancelToken? cancel}) =>
      listing.list(testConfig(), 'g1', cancel: cancel);

  group('list', () {
    test('SnapshotsFound: sorted, default selection, counts', () async {
      await threeSnapshots();
      final SnapshotListResult r = await list();
      expect(r, isA<SnapshotsFound>());
      final SnapshotsFound f = r as SnapshotsFound;
      expect(f.snapshots.map((SnapshotInfo i) => i.folderName), <String>[
        '2025-01-12_10-00-00_laptop',
        '2025-01-11_10-00-00_phone',
        '2025-01-10_10-00-00_laptop',
      ]);
      expect(f.defaultSelection, f.snapshots.first);
      expect(
        f.snapshots.first.name,
        SnapshotName.tryParse('2025-01-12_10-00-00_laptop'),
      );
      expect(f.partialCount, 1);
      expect(f.ignoredCount, 1);
      expect(() => f.snapshots.add(f.snapshots.first), throwsUnsupportedError);
    });

    test('uses one list call, no details, and closes the handle', () async {
      await threeSnapshots();
      await list();
      expect(s.calls.map((RecordedCall c) => c.toString()), <String>[
        'list($testGameFolder)',
      ]);
      expect(opener.openCount, 1);
      expect(opener.closeCount, 1);
    });

    test('NoSnapshots(empty) with only partials and look-alikes', () async {
      await mkdirs(fake, game);
      await mkdirs(fake, game.child('.partial-2025-01-13_10-00-00_laptop'));
      await mkdirs(fake, game.child('2025-02-30_10-00-00_laptop'));
      await putFile(fake, game.child('2025-01-13_10-00-00_laptop'), 1);
      final SnapshotListResult r = await list();
      expect(r, isA<NoSnapshots>());
      expect((r as NoSnapshots).reason, NoSnapshotsReason.empty);
      expect(r.partialCount, 1);
    });

    test('NoSnapshots(folderMissing) when the base path exists', () async {
      final SnapshotListResult r = await list();
      expect((r as NoSnapshots).reason, NoSnapshotsReason.folderMissing);
      expect(s.calls.map((RecordedCall c) => c.method), <RemoteMethod>[
        RemoteMethod.list,
        RemoteMethod.stat,
      ]);
      expect(s.calls.last.path.isRoot, isTrue);
    });

    test('basePathMissing when the root is missing too', () async {
      s.failOn(RemoteMethod.list, error: () => const StorageNotFound('x'));
      s.failOn(RemoteMethod.stat, error: () => const StorageNotFound('x'));
      // stat of a missing path returns null on a real storage; emulate it.
      final _NullStat n = _NullStat();
      opener.storage = n;
      final SnapshotListResult r = await list();
      expect((r as ListingFailed).error.kind, SyncErrorKind.basePathMissing);
    });

    test('a game folder that is a file gives kind other', () async {
      await putFile(fake, game, 3);
      final SnapshotListResult r = await list();
      expect((r as ListingFailed).error.kind, SyncErrorKind.other);
    });

    final List<(String, Object Function(), SyncErrorKind)>
    errors = <(String, Object Function(), SyncErrorKind)>[
      ('network', () => const StorageNetworkError('x'), SyncErrorKind.network),
      (
        'credentials',
        () => const StorageAuthFailed('x'),
        SyncErrorKind.wrongCredentials,
      ),
      (
        'forbidden',
        () => const StorageAuthFailed('x', reason: AuthFailedReason.forbidden),
        SyncErrorKind.forbidden,
      ),
      (
        'password unavailable',
        () => const StorageAuthFailed(
          'x',
          reason: AuthFailedReason.passwordUnavailable,
        ),
        SyncErrorKind.passwordUnavailable,
      ),
      (
        'trust',
        () => const StorageTrustRequired(
          'x',
          problem: TrustProblem.plainHttpNotConfirmed,
        ),
        SyncErrorKind.trustRequired,
      ),
      (
        'access lost',
        () => const StorageAccessLost('x', reason: AccessLostReason.permission),
        SyncErrorKind.accessLost,
      ),
      ('other', () => const StorageOtherError('x'), SyncErrorKind.other),
      ('unexpected', () => StateError('x'), SyncErrorKind.other),
    ];
    for (final (String name, Object Function() make, SyncErrorKind kind)
        in errors) {
      test('error $name gives ${kind.name}', () async {
        s.failOn(RemoteMethod.list, error: make);
        final SnapshotListResult r = await list();
        expect((r as ListingFailed).error.kind, kind);
      });
    }

    test('access lost keeps the reason', () async {
      s.failOn(
        RemoteMethod.list,
        error: () =>
            const StorageAccessLost('x', reason: AccessLostReason.unavailable),
      );
      final ListingFailed r = await list() as ListingFailed;
      expect(r.error.accessLost, AccessLostReason.unavailable);
    });

    test('trust required carries the exception', () async {
      const StorageTrustRequired t = StorageTrustRequired(
        'x',
        problem: TrustProblem.plainHttpNotConfirmed,
      );
      s.failOn(RemoteMethod.list, error: () => t);
      final ListingFailed r = await list() as ListingFailed;
      expect(r.error.trust, same(t));
    });

    test('invalidRemote when the opener throws', () async {
      opener.openError = const StorageOtherError('The server address is bad.');
      final SnapshotListResult r = await list();
      expect((r as ListingFailed).error.kind, SyncErrorKind.invalidRemote);
      expect(r.error.message, 'The server address is bad.');
      expect(opener.closeCount, 0);
    });

    test('an opener that throws something else is invalidRemote too', () async {
      opener.openError = StateError('x');
      final SnapshotListResult r = await list();
      expect((r as ListingFailed).error.kind, SyncErrorKind.invalidRemote);
    });

    test('gameMissing, remoteMissing and invalidGameFolderName', () async {
      expect(
        ((await listing.list(testConfig(), 'zzz')) as ListingFailed).error.kind,
        SyncErrorKind.gameMissing,
      );
      expect(
        ((await listing.list(
          AppConfig(games: const <Game>[testGame]),
          'g1',
        )) as ListingFailed).error.kind,
        SyncErrorKind.remoteMissing,
      );
      expect(
        ((await listing.list(
          testConfig(game: testGame.copyWith(label: '???')),
          'g1',
        )) as ListingFailed).error.kind,
        SyncErrorKind.invalidGameFolderName,
      );
      expect(opener.openCount, 0);
    });

    test('a network error twice, then success', () async {
      await threeSnapshots();
      s.failOn(
        RemoteMethod.list,
        first: 2,
        error: () => const StorageNetworkError('x'),
      );
      expect(await list(), isA<SnapshotsFound>());
      expect(wait.delays, <Duration>[
        const Duration(seconds: 1),
        const Duration(seconds: 2),
      ]);
    });

    test('a network error four times is a network error', () async {
      s.failOn(RemoteMethod.list, error: () => const StorageNetworkError('x'));
      final ListingFailed r = await list() as ListingFailed;
      expect(r.error.kind, SyncErrorKind.network);
      expect(s.callsOf(RemoteMethod.list), hasLength(4));
    });

    test(
      'cancel during list gives ListingCancelled and closes the handle',
      () async {
        final Gate g = s.hold(RemoteMethod.list);
        final CancelToken t = CancelToken();
        final Future<SnapshotListResult> f = list(cancel: t);
        await g.waitForArrivals(1);
        t.cancel();
        expect(await f, isA<ListingCancelled>());
        expect(opener.closeCount, 1);
        expect(g.sawCancelledToken, isTrue);
      },
    );

    test('a token cancelled before the call opens nothing', () async {
      final CancelToken t = CancelToken()..cancel();
      expect(await list(cancel: t), isA<ListingCancelled>());
      expect(opener.openCount, 0);
    });

    test(
      'a cancel during a root stat that still returns is cancelled',
      () async {
        final Gate g = s.hold(RemoteMethod.stat, honorCancel: false);
        final CancelToken t = CancelToken();
        final Future<SnapshotListResult> f = list(cancel: t);
        await g.waitForArrivals(1);
        t.cancel();
        g.open();
        expect(await f, isA<ListingCancelled>());
        expect(opener.closeCount, 1);
      },
    );

    test('a cancel during a list that still returns is cancelled', () async {
      await threeSnapshots();
      final Gate g = s.hold(RemoteMethod.list, honorCancel: false);
      final CancelToken t = CancelToken();
      final Future<SnapshotListResult> f = list(cancel: t);
      await g.waitForArrivals(1);
      t.cancel();
      g.open();
      expect(await f, isA<ListingCancelled>());
      expect(opener.closeCount, 1);
    });

    test('a call that is not cancelled still returns its result', () async {
      await threeSnapshots();
      final Gate g = s.hold(RemoteMethod.list, honorCancel: false);
      final Future<SnapshotListResult> f = list(cancel: CancelToken());
      await g.waitForArrivals(1);
      g.open();
      expect(await f, isA<SnapshotsFound>());
    });

    test('a cancel during the final log write is cancelled', () async {
      await threeSnapshots();
      final _GatedLog gated = _GatedLog(log);
      listing = makeListing(opener, gated, wait: wait);
      final CancelToken t = CancelToken();
      final Future<SnapshotListResult> f = listing.list(
        testConfig(),
        'g1',
        cancel: t,
      );
      await gated.arrived.future;
      t.cancel();
      gated.release.complete();
      expect(await f, isA<ListingCancelled>());
      expect(opener.closeCount, 1);
    });

    test('never writes: only list and stat reach the remote', () async {
      await threeSnapshots();
      await list();
      await listing.list(testConfig(), 'g1');
      s = FaultyRemoteStorage(FakeRemoteStorage());
      opener.storage = s;
      await list();
      for (final RecordedCall c in s.calls) {
        expect(<RemoteMethod>{
          RemoteMethod.list,
          RemoteMethod.stat,
        }, contains(c.method));
      }
    });
  });

  group('listIn', () {
    test('lists on an open storage and writes no log entry', () async {
      await threeSnapshots();
      final SnapshotListResult r = await listing.listIn(s, game);
      expect(r, isA<SnapshotsFound>());
      expect(await log.read(), isEmpty);
      expect(opener.openCount, 0);
    });

    test('never throws: errors and cancel are results', () async {
      s.failOn(RemoteMethod.list, error: () => StateError('x'));
      expect(await listing.listIn(s, game), isA<ListingFailed>());
      final CancelToken t = CancelToken()..cancel();
      expect(
        await listing.listIn(fake, game, cancel: t),
        isA<ListingCancelled>(),
      );
    });
  });

  group('watch', () {
    test(
      'state order: loading, ready, one per snapshot, complete, closed',
      () async {
        await threeSnapshots();
        final List<SnapshotListState> states = await listing
            .watch(testConfig(), 'g1')
            .toList();
        expect(states.first, isA<ListLoading>());
        final List<ListReady> ready = states.skip(1).cast<ListReady>().toList();
        expect(ready, hasLength(4));
        expect(
          ready.first.details.values.every(
            (SnapshotDetails d) => d is DetailsPending,
          ),
          isTrue,
        );
        expect(ready.first.detailsComplete, isFalse);
        final SnapshotName newest = SnapshotName.tryParse(
          '2025-01-12_10-00-00_laptop',
        )!;
        final SnapshotName mid = SnapshotName.tryParse(
          '2025-01-11_10-00-00_phone',
        )!;
        final SnapshotName oldest = SnapshotName.tryParse(
          '2025-01-10_10-00-00_laptop',
        )!;
        expect(ready[1].details[newest], const DetailsLoaded(2, 25));
        expect(ready[1].details[mid], const DetailsPending());
        expect(ready[1].detailsComplete, isFalse);
        expect(ready[2].details[mid], const DetailsLoaded(0, 0));
        expect(ready[2].details[oldest], const DetailsPending());
        expect(ready[2].detailsComplete, isFalse);
        expect(ready[3].details[oldest], const DetailsLoaded(1, 10));
        expect(ready[3].detailsComplete, isTrue);
        expect(ready.last.defaultSelection.name, newest);
        expect(ready.last.partialCount, 1);
        expect(ready.last.ignoredCount, 1);
        expect(opener.closeCount, 1);
      },
    );

    test('the list is reported before the first detail request', () async {
      await threeSnapshots();
      final Gate g = s.hold(
        RemoteMethod.list,
        path: game.child('2025-01-12_10-00-00_laptop'),
      );
      final List<SnapshotListState> seen = <SnapshotListState>[];
      final StreamSubscription<SnapshotListState> sub = listing
          .watch(testConfig(), 'g1')
          .listen(seen.add);
      await g.waitForArrivals(1);
      await Future<void>.delayed(Duration.zero);
      expect(seen.map((SnapshotListState e) => e.runtimeType), <Type>[
        ListLoading,
        ListReady,
      ]);
      g.open();
      await sub.asFuture<void>();
      expect(seen.last, isA<ListReady>());
    });

    test('states are immutable', () async {
      await threeSnapshots();
      final ListReady r =
          (await listing.watch(testConfig(), 'g1').toList()).last as ListReady;
      expect(() => r.snapshots.add(r.snapshots.first), throwsUnsupportedError);
      expect(
        () => r.details[r.snapshots.first.name] = const DetailsGone(),
        throwsUnsupportedError,
      );
    });

    test('ListEmpty for no snapshots, then the stream closes', () async {
      final List<SnapshotListState> states = await listing
          .watch(testConfig(), 'g1')
          .toList();
      expect(states, hasLength(2));
      expect(states.last, isA<ListEmpty>());
      expect(
        (states.last as ListEmpty).reason,
        NoSnapshotsReason.folderMissing,
      );
      expect(opener.closeCount, 1);
    });

    test('ListFailed for an error, then the stream closes', () async {
      s.failOn(RemoteMethod.list, error: () => const StorageAuthFailed('no'));
      final List<SnapshotListState> states = await listing
          .watch(testConfig(), 'g1')
          .toList();
      expect(states.map((SnapshotListState e) => e.runtimeType), <Type>[
        ListLoading,
        ListFailed,
      ]);
      expect(
        (states.last as ListFailed).error.kind,
        SyncErrorKind.wrongCredentials,
      );
    });

    test(
      'an unexpected exception arrives as a state, not as an event',
      () async {
        s.failOn(RemoteMethod.list, error: () => StateError('boom'));
        final List<SnapshotListState> states = <SnapshotListState>[];
        final Completer<void> done = Completer<void>();
        listing
            .watch(testConfig(), 'g1')
            .listen(
              states.add,
              onError: (Object e) => fail('error event: $e'),
              onDone: done.complete,
            );
        await done.future;
        expect((states.last as ListFailed).error.kind, SyncErrorKind.other);
      },
    );

    test(
      'an unexpected exception inside the walk is a failed detail',
      () async {
        await threeSnapshots();
        s.failOn(
          RemoteMethod.list,
          path: game.child('2025-01-12_10-00-00_laptop'),
          error: () => StateError('boom'),
        );
        final List<SnapshotListState> states = await listing
            .watch(testConfig(), 'g1')
            .toList();
        final ListReady last = states.last as ListReady;
        final SnapshotName newest = SnapshotName.tryParse(
          '2025-01-12_10-00-00_laptop',
        )!;
        expect(
          (last.details[newest] as DetailsFailed).error.kind,
          SyncErrorKind.other,
        );
        expect(last.detailsComplete, isTrue);
        expect(last.details.values.whereType<DetailsNotLoaded>(), hasLength(2));
      },
    );

    test('a failed detail stops the rest; the list stays usable', () async {
      await threeSnapshots();
      s.failOn(
        RemoteMethod.list,
        path: game.child('2025-01-11_10-00-00_phone'),
        error: () => const StorageAuthFailed('no'),
      );
      final ListReady last =
          (await listing.watch(testConfig(), 'g1').toList()).last as ListReady;
      final List<SnapshotDetails> d = last.snapshots
          .map((SnapshotInfo i) => last.details[i.name]!)
          .toList();
      expect(d[0], const DetailsLoaded(2, 25));
      expect(d[1], isA<DetailsFailed>());
      expect(d[2], const DetailsNotLoaded());
      expect(last.snapshots, hasLength(3));
      expect(last.detailsComplete, isTrue);
      // No request for the third snapshot.
      expect(
        s.calls.where(
          (RecordedCall c) => c.path.toString().contains('2025-01-10'),
        ),
        isEmpty,
      );
    });

    test('a gone snapshot does not stop the walk', () async {
      await threeSnapshots();
      s.failOn(
        RemoteMethod.list,
        path: game.child('2025-01-11_10-00-00_phone'),
        error: () => const StorageNotFound('gone'),
      );
      final ListReady last =
          (await listing.watch(testConfig(), 'g1').toList()).last as ListReady;
      final List<SnapshotDetails> d = last.snapshots
          .map((SnapshotInfo i) => last.details[i.name]!)
          .toList();
      expect(d, <SnapshotDetails>[
        const DetailsLoaded(2, 25),
        const DetailsGone(),
        const DetailsLoaded(1, 10),
      ]);
    });

    test('tooLarge does not stop the walk', () async {
      await threeSnapshots();
      listing = makeListing(
        opener,
        log,
        wait: wait,
        limits: const DetailsLimits(maxFiles: 1),
      );
      final ListReady last =
          (await listing.watch(testConfig(), 'g1').toList()).last as ListReady;
      final List<SnapshotDetails> d = last.snapshots
          .map((SnapshotInfo i) => last.details[i.name]!)
          .toList();
      expect(d[0], const DetailsFailed(SyncError.tooLarge));
      expect(d[1], const DetailsLoaded(0, 0));
      expect(d[2], const DetailsLoaded(1, 10));
    });

    test(
      'cancel during the list: no emit, handle closed, stream never errors',
      () async {
        final Gate g = s.hold(RemoteMethod.list);
        final List<SnapshotListState> seen = <SnapshotListState>[];
        final StreamSubscription<SnapshotListState> sub = listing
            .watch(testConfig(), 'g1')
            .listen(seen.add, onError: (Object e) => fail('error event: $e'));
        await g.waitForArrivals(1);
        await sub.cancel();
        await eventually(
          () async =>
              opener.closeCount == 1 &&
              (await log.read()).any(
                (LogEntry e) => e.operation == 'snapshots.list',
              ),
          reason: 'handle closed and cancelled entry logged',
        );
        expect(seen.map((SnapshotListState e) => e.runtimeType), <Type>[
          ListLoading,
        ]);
        expect(g.sawCancelledToken, isTrue);
        expect(opener.closeCount, 1);
        final List<LogEntry> entries = await log.read();
        expect(entries.single.fields['result'], 'cancelled');
      },
    );

    test(
      'cancel during the details: no request after the one in flight',
      () async {
        await threeSnapshots();
        final Gate g = s.hold(
          RemoteMethod.list,
          path: game.child('2025-01-12_10-00-00_laptop'),
        );
        final StreamSubscription<SnapshotListState> sub = listing
            .watch(testConfig(), 'g1')
            .listen((_) {});
        await g.waitForArrivals(1);
        final int before = s.calls.length;
        await sub.cancel();
        await eventually(
          () async =>
              opener.closeCount == 1 &&
              (await log.read()).any(
                (LogEntry e) => e.operation == 'snapshots.details',
              ),
          reason: 'handle closed and details entry logged',
        );
        expect(s.calls.length, before);
        expect(opener.closeCount, 1);
        final LogEntry details = (await log.read()).firstWhere(
          (LogEntry e) => e.operation == 'snapshots.details',
        );
        expect(details.fields['cancelled'], 'true');
        expect(details.fields['notLoaded'], '3');
      },
    );

    test(
      'the stream is single-subscription and does nothing until listened',
      () async {
        await threeSnapshots();
        final Stream<SnapshotListState> st = listing.watch(testConfig(), 'g1');
        await Future<void>.delayed(Duration.zero);
        expect(opener.openCount, 0);
        await st.toList();
        expect(() => st.listen((_) {}), throwsStateError);
      },
    );

    test('a missing game gives ListFailed(gameMissing)', () async {
      final List<SnapshotListState> states = await listing
          .watch(testConfig(), 'zzz')
          .toList();
      expect((states.last as ListFailed).error.kind, SyncErrorKind.gameMissing);
    });
  });

  group('log entries', () {
    Future<LogEntry> only(String op) async =>
        (await log.read()).singleWhere((LogEntry e) => e.operation == op);

    test('found: info with the counts, no label, no locator', () async {
      await threeSnapshots();
      await list();
      final LogEntry e = await only('snapshots.list');
      expect(e.level, LogLevel.info);
      expect(e.fields, <String, String>{
        'game': 'g1',
        'folder': testGameFolder,
        'remote': 'storageFolder',
        'result': 'found',
        'snapshots': '3',
        'partials': '1',
        'ignored': '1',
      });
      final String all = '${e.message} ${e.fields}';
      expect(all, isNot(contains('Zelda')));
      expect(all, isNot(contains('locator-secret')));
    });

    test('empty and folderMissing: info', () async {
      await list();
      final LogEntry e = await only('snapshots.list');
      expect(e.level, LogLevel.info);
      expect(e.fields['result'], 'folderMissing');
      expect(e.fields['snapshots'], '0');
    });

    test('failure: error with kind and exception type', () async {
      s.failOn(RemoteMethod.list, error: () => const StorageAuthFailed('no'));
      await list();
      final LogEntry e = await only('snapshots.list');
      expect(e.level, LogLevel.error);
      expect(e.fields['kind'], 'wrongCredentials');
      expect(e.fields['error'], 'StorageAuthFailed');
      expect(e.fields['remote'], 'storageFolder');
    });

    test('webdav remote type is named', () async {
      final WebDavRemote r = const WebDavRemote(
        id: 'r1',
        name: 'n',
        url: 'https://host/dav',
        username: 'u',
      );
      await listing.list(testConfig(remote: r), 'g1');
      expect((await only('snapshots.list')).fields['remote'], 'webdav');
    });

    test(
      'a failure before the remote is known has no remote or folder',
      () async {
        await listing.list(testConfig(), 'zzz');
        final LogEntry e = await only('snapshots.list');
        expect(e.fields.keys, containsAll(<String>['game', 'kind']));
        expect(e.fields.containsKey('remote'), isFalse);
      },
    );

    test('details: one entry per walk with the counts', () async {
      await threeSnapshots();
      await listing.watch(testConfig(), 'g1').toList();
      final List<LogEntry> entries = await log.read();
      expect(
        entries.where((LogEntry e) => e.operation == 'snapshots.details'),
        hasLength(1),
      );
      final LogEntry e = await only('snapshots.details');
      expect(e.level, LogLevel.info);
      expect(e.fields, <String, String>{
        'game': 'g1',
        'loaded': '3',
        'gone': '0',
        'failed': '0',
        'notLoaded': '0',
        'cancelled': 'false',
      });
    });

    test('details: warning when a snapshot failed', () async {
      await threeSnapshots();
      s.failOn(
        RemoteMethod.list,
        path: game.child('2025-01-11_10-00-00_phone'),
        error: () => const StorageAuthFailed('no'),
      );
      await listing.watch(testConfig(), 'g1').toList();
      final LogEntry e = await only('snapshots.details');
      expect(e.level, LogLevel.warning);
      expect(e.fields['failed'], '1');
      expect(e.fields['notLoaded'], '1');
      expect(e.fields['loaded'], '1');
    });

    test('no details entry when there is no snapshot', () async {
      await listing.watch(testConfig(), 'g1').toList();
      expect(
        (await log.read()).where(
          (LogEntry e) => e.operation == 'snapshots.details',
        ),
        isEmpty,
      );
    });
  });
}

/// A storage whose list is missing and whose root does not exist.
final class _NullStat extends FakeRemoteStorage {
  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) =>
      throw const StorageNotFound('missing');

  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) async => null;
}

/// Holds the `snapshots.list` log write until the test releases it.
final class _GatedLog implements OperationLog {
  _GatedLog(this._inner);
  final OperationLog _inner;
  final Completer<void> arrived = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) async {
    if (operation == 'snapshots.list') {
      if (!arrived.isCompleted) arrived.complete();
      await release.future;
    }
    await _inner.add(level, operation, message, fields: fields);
  }

  @override
  Future<List<LogEntry>> read({int? limit}) => _inner.read(limit: limit);
}
