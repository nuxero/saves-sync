// Runs the push against a real WebDAV server (spec push, PU11.7, design
// 12.4). tool/webdav-servers/start.sh sets the variables for rclone, Apache,
// nginx and Nextcloud. Skipped when WEBDAV_TEST_URL is unset. Expectations
// that differ by server come only from test/fakes/server_profiles.dart.
//
// The 10,000-file group uploads about 10,000 files, so it gets 20 minutes.
// PUSH_FILES sets the number of files (default 10,000); a CI entry that is
// too slow lowers it (design 12.4).
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../engine/test_support.dart';
import '../fakes/server_profiles.dart';
import '../fakes/target_trees.dart';
import '../fakes/webdav_test_server.dart';

const int mib = 1024 * 1024;

void main() {
  final TestServer? server = TestServer.fromEnvironment();
  if (server == null) {
    test('server tests', () {}, skip: 'WEBDAV_TEST_URL is not set');
    return;
  }
  final ServerProfile profile = server.profile;
  final RelPath game = RelPath(<String>[testGameFolder]);
  final DateTime now = DateTime.utc(2025, 3, 1, 12);
  const String snap = '2025-03-01_12-00-00_deck';

  group('${server.name}:', () {
    tearDownAll(server.cleanUp);

    late Directory tmp;
    late Directory target;
    late InMemoryOperationLog log;
    late InMemoryOperationJournal journal;
    late OperationCoordinator coordinator;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('push_server_test');
      target = Directory(p.join(tmp.path, 'target'))..createSync();
      log = InMemoryOperationLog();
      journal = InMemoryOperationJournal();
      coordinator = OperationCoordinator();
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    Future<PushService> service({String? password}) async => PushService(
      opener: await server.opener(log: log, password: password),
      target: LocalFolderAccess(),
      config: InMemoryConfigRepository(),
      journal: journal,
      coordinator: coordinator,
      log: log,
      now: () => now,
    );

    AppConfig config(String base) => AppConfig(
      device: const DeviceSettings(deviceName: 'deck'),
      remotes: <Remote>[server.remote(base: base)],
      games: <Game>[testGame.copyWith(targetFolder: target.path)],
    );

    Future<RemoteHandle> handle(String base) async =>
        (await server.opener(log: log)).open(server.remote(base: base));

    /// A small target with names every server in the matrix accepts.
    Map<String, Uint8List> makeTarget({int bigMiB = 0}) {
      final Map<String, Uint8List> files = <String, Uint8List>{
        'profile.sav': bytesOf(1, 4000),
        'zero.bin': Uint8List(0),
        'slots/one.sav': bytesOf(2, 10),
        'slots/deep/two.sav': bytesOf(3, 300000),
        'with space/a b.txt': bytesOf(4, 9),
        '名前/ファイル.dat': bytesOf(5, 77),
        if (bigMiB > 0) 'big.bin': bytesOf(6, bigMiB * mib),
      };
      for (final MapEntry<String, Uint8List> e in files.entries) {
        final File f = File(p.join(target.path, e.key))
          ..parent.createSync(recursive: true);
        f.writeAsBytesSync(e.value);
      }
      Directory(p.join(target.path, 'empty')).createSync();
      return files;
    }

    Future<List<int>> readAll(RemoteStorage s, RelPath path) async {
      final BytesBuilder b = BytesBuilder(copy: false);
      await for (final List<int> c in s.download(path)) {
        b.add(c);
      }
      return b.takeBytes();
    }

    test('a small tree arrives: names, sizes and bytes', () async {
      final String base = await server.freshFolder('push');
      final Map<String, Uint8List> files = makeTarget();
      final PushResult r = await (await service())
          .start(config(base), 'g1')
          .result;
      expect(r, isA<PushSucceeded>(), reason: '$r');

      final RemoteHandle h = await handle(base);
      final RelPath root = game.child(snap);
      for (final MapEntry<String, Uint8List> e in files.entries) {
        final RelPath path = RelPath(<String>[
          ...root.segments,
          ...e.key.split('/'),
        ]);
        final RemoteEntry? st = await h.storage.stat(path);
        expect(st, isNotNull, reason: e.key);
        expect(st!.size, e.value.length, reason: e.key);
        expect(await readAll(h.storage, path), e.value, reason: e.key);
      }
      expect(await h.storage.stat(root.child('empty')), isNotNull);
      // No partial is left, and the snapshot is the only thing listed.
      expect(await h.storage.stat(game.child('.partial-$snap')), isNull);
      h.close();

      // The listing of the next spec sees it as one snapshot.
      final SnapshotListResult listing = await SnapshotListing(
        opener: await server.opener(log: log),
        log: log,
      ).list(config(base), 'g1');
      final SnapshotsFound found = listing as SnapshotsFound;
      expect(found.snapshots.single.folderName, snap);
      expect(found.partialCount, 0);
      expect(journal.records, isEmpty);
    });

    test('a second push in the same second does not overwrite', () async {
      final String base = await server.freshFolder('push');
      makeTarget();
      final PushService s = await service();
      expect(await s.start(config(base), 'g1').result, isA<PushSucceeded>());
      final PushResult again = await s.start(config(base), 'g1').result;
      expect((again as PushFailed).error.kind, SyncErrorKind.snapshotExists);
      final RemoteHandle h = await handle(base);
      expect(
        await readAll(h.storage, game.child(snap).child('profile.sav')),
        bytesOf(1, 4000),
      );
      h.close();
    });

    test('a newer snapshot asks for a confirmation', () async {
      final String base = await server.freshFolder('push');
      makeTarget();
      final RemoteHandle h = await handle(base);
      await h.storage.createFolder(game);
      await h.storage.createFolder(game.child('2025-03-01_12-00-01_laptop'));
      h.close();
      final PushResult r = await (await service())
          .start(config(base), 'g1')
          .result;
      expect(r, isA<PushNeedsConfirmation>());
      final PushResult ok = await (await service())
          .start(
            config(base),
            'g1',
            confirmed: <PushWarningKind>{PushWarningKind.clockBehind},
          )
          .result;
      expect(ok, isA<PushSucceeded>());
    });

    test('a cancel in the middle of an upload leaves no partial', () async {
      final String base = await server.freshFolder('push');
      makeTarget(bigMiB: 48);
      final OperationRun<PushResult> run = (await service()).start(
        config(base),
        'g1',
      );
      run.progress.listen((OperationProgress pr) {
        if (pr.phase == OperationPhase.uploading && pr.bytesDone > 2 * mib) {
          run.cancel();
        }
      });
      final PushResult r = await run.result;
      expect(r, isA<PushCancelled>(), reason: '$r');
      expect((r as PushCancelled).cleanup.state, PartialCleanupState.deleted);
      final RemoteHandle h = await handle(base);
      // `stat` finds dot names even where a listing does not (nginx).
      expect(await h.storage.stat(game.child('.partial-$snap')), isNull);
      expect(await h.storage.stat(game.child(snap)), isNull);
      h.close();
      expect(journal.records, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('10,000 files: every count and size', () async {
      final int files =
          int.tryParse(Platform.environment['PUSH_FILES'] ?? '') ?? 10000;
      final String base = await server.freshFolder('push');
      int total = 0;
      for (int i = 0; i < files; i++) {
        final Directory d = Directory(p.join(target.path, 'd${i ~/ 100}'));
        if (i % 100 == 0) d.createSync();
        final int size = i % 1000;
        total += size;
        File(p.join(d.path, 'f$i.bin')).writeAsBytesSync(bytesOf(i, size));
      }
      final Stopwatch w = Stopwatch()..start();
      final PushResult r = await (await service())
          .start(config(base), 'g1')
          .result;
      w.stop();
      // ignore: avoid_print
      print(
        '${server.name}: push of $files files took ${w.elapsed.inSeconds} s',
      );
      expect(r, isA<PushSucceeded>(), reason: '$r');

      final List<SnapshotListState> states = await SnapshotListing(
        opener: await server.opener(log: log),
        log: log,
      ).watch(config(base), 'g1').toList();
      final ListReady last = states.last as ListReady;
      expect(last.detailsComplete, isTrue);
      expect(
        last.details[last.snapshots.single.name],
        DetailsLoaded(files, total),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    if (profile.refusedNameEndings.isNotEmpty) {
      test('a name the server refuses fails the push and cleans up', () async {
        final String base = await server.freshFolder('push');
        File(p.join(target.path, 'a.sav')).writeAsBytesSync(bytesOf(1, 5));
        File(p.join(target.path, 'x${profile.refusedNameEndings.first}'))
            .writeAsBytesSync(bytesOf(2, 5));
        final PushResult r = await (await service())
            .start(config(base), 'g1')
            .result;
        expect(r, isA<PushFailed>(), reason: '$r');
        expect((r as PushFailed).cleanup.state, PartialCleanupState.deleted);
        final RemoteHandle h = await handle(base);
        expect(await h.storage.stat(game.child('.partial-$snap')), isNull);
        h.close();
      });
    }

    // Last: some servers slow down after repeated failed logins (WC2.5).
    test('a wrong password is wrongCredentials', () async {
      final String base = await server.freshFolder('push');
      makeTarget();
      final PushResult r = await (await service(password: 'not-the-password'))
          .start(config(base), 'g1')
          .result;
      expect((r as PushFailed).error.kind, SyncErrorKind.wrongCredentials);
      expect(r.cleanup.state, PartialCleanupState.notCreated);
    });
  });
}
