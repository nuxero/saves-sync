// Runs the listing against a real WebDAV server (spec snapshot-listing,
// SL9.5, design 13). tool/webdav-servers/start.sh sets the variables for
// rclone, Apache, nginx and Nextcloud. Skipped when WEBDAV_TEST_URL is unset.
// Expectations that differ by server come only from
// test/fakes/server_profiles.dart.
//
// The 10,000-file group uploads about 10,000 files, so it gets 20 minutes.
// SNAPSHOT_LISTING_FILES sets the files per snapshot (default 2,000, for 5
// snapshots); a CI entry that is too slow lowers it (design 13).
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../engine/test_support.dart';
import '../fakes/server_profiles.dart';
import '../fakes/snapshot_trees.dart';
import '../fakes/webdav_test_server.dart';

void main() {
  final TestServer? server = TestServer.fromEnvironment();
  if (server == null) {
    test('server tests', () {}, skip: 'WEBDAV_TEST_URL is not set');
    return;
  }
  final ServerProfile profile = server.profile;
  final RelPath game = RelPath(<String>[testGameFolder]);

  group('${server.name}:', () {
    tearDownAll(server.cleanUp);

    late InMemoryOperationLog log;
    setUp(() => log = InMemoryOperationLog());

    Future<SnapshotListing> listing({String? password}) async =>
        SnapshotListing(
          opener: await server.opener(log: log, password: password),
          log: log,
        );

    Future<RemoteHandle> handle(String base) async =>
        (await server.opener(log: log)).open(server.remote(base: base));

    test('look-alike names: results, counts and details', () async {
      final String base = await server.freshFolder('sl');
      final RemoteHandle h = await handle(base);
      bool usable(NameRow r) => r.portable && !profile.refuses(r.name);
      await buildLookAlikeGameFolder(h.storage, game, include: usable);
      h.close();

      int count(NameClass c) => lookAlikeRows
          .where(
            (NameRow r) =>
                usable(r) &&
                r.expected == c &&
                profile.listedName(r.name) != null,
          )
          .length;

      final SnapshotListing l = await listing();
      final List<SnapshotListState> states = await l
          .watch(testConfig(remote: server.remote(base: base)), 'g1')
          .toList();
      final ListReady last = states.last as ListReady;
      expect(last.snapshots, hasLength(count(NameClass.snapshot)));
      expect(last.partialCount, count(NameClass.partial));
      expect(last.ignoredCount, count(NameClass.ignored));
      expect(last.detailsComplete, isTrue);
      for (final SnapshotInfo s in last.snapshots) {
        expect(last.details[s.name], const DetailsLoaded(2, 15));
      }
      if (profile.hidesDotNames) expect(last.partialCount, 0);
    });

    test('a missing game folder is NoSnapshots(folderMissing)', () async {
      final String base = await server.freshFolder('sl');
      final SnapshotListResult r = await (await listing()).list(
        testConfig(remote: server.remote(base: base)),
        'g1',
      );
      expect((r as NoSnapshots).reason, NoSnapshotsReason.folderMissing);
    });

    test('a missing base path is basePathMissing', () async {
      final SnapshotListResult r = await (await listing()).list(
        testConfig(remote: server.remote(base: 'sl-no-such-base-folder')),
        'g1',
      );
      expect((r as ListingFailed).error.kind, SyncErrorKind.basePathMissing);
    });

    test('10,000 files in 5 snapshots: every count and total', () async {
      final int per =
          int.tryParse(Platform.environment['SNAPSHOT_LISTING_FILES'] ?? '') ??
          2000;
      final String base = await server.freshFolder('sl');
      final RemoteHandle h = await handle(base);
      final Stopwatch upload = Stopwatch()..start();
      final List<BigSnapshot> expected = await buildBigTree(
        h.storage,
        game,
        filesPerSnapshot: per,
        parallel: 4,
      );
      upload.stop();
      h.close();

      final Stopwatch details = Stopwatch()..start();
      final List<SnapshotListState> states = await (await listing())
          .watch(testConfig(remote: server.remote(base: base)), 'g1')
          .toList();
      details.stop();
      // ignore: avoid_print
      print(
        '${server.name}: upload ${upload.elapsed.inSeconds} s, '
        'list and details ${details.elapsed.inSeconds} s '
        '(${expected.length * per} files)',
      );

      final ListReady last = states.last as ListReady;
      expect(last.detailsComplete, isTrue);
      expect(last.snapshots.map((SnapshotInfo s) => s.folderName), <String>[
        for (final BigSnapshot b in expected) b.name,
      ]);
      for (final BigSnapshot b in expected) {
        expect(
          last.details[SnapshotName.tryParse(b.name)!],
          DetailsLoaded(b.files, b.bytes),
          reason: b.name,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    // Last: some servers slow down after repeated failed logins (WC2.5).
    test('a wrong password is wrongCredentials', () async {
      final String base = await server.freshFolder('sl');
      final SnapshotListResult r = await (await listing(
        password: 'not-the-password',
      )).list(testConfig(remote: server.remote(base: base)), 'g1');
      expect((r as ListingFailed).error.kind, SyncErrorKind.wrongCredentials);
    });
  });
}
