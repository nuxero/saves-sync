import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/engine/snapshot_details.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../engine/test_support.dart';
import '../fakes/fake_secret_store.dart';
import '../fakes/snapshot_trees.dart';

void main() {
  late Directory tmp;
  late SnapshotListing listing;
  late InMemoryOperationLog log;
  final RelPath game = RelPath(<String>[testGameFolder]);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('listing_folder_test');
    log = InMemoryOperationLog();
    final RemoteOpener opener = AppRemoteOpener(
      folders: LocalFolderAccess(),
      secrets: _NoSecrets(),
      log: log,
    );
    listing = SnapshotListing(opener: opener, log: log);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Remote remote([String? folder]) =>
      StorageFolderRemote(id: 'r1', name: 'n', folder: folder ?? tmp.path);

  Future<RemoteStorage> storage() async {
    final RemoteHandle h = AppRemoteOpener(
      folders: LocalFolderAccess(),
      secrets: _NoSecrets(),
      log: log,
    ).open(remote());
    return h.storage;
  }

  test('the look-alike game folder: results and counts', () async {
    await buildLookAlikeGameFolder(await storage(), game);
    final SnapshotListResult r = await listing.list(
      testConfig(remote: remote()),
      'g1',
    );
    final SnapshotsFound f = r as SnapshotsFound;
    expect(f.snapshots, hasLength(rowsOf(NameClass.snapshot).length));
    expect(f.partialCount, rowsOf(NameClass.partial).length);
    expect(f.ignoredCount, rowsOf(NameClass.ignored).length);
    expect(f.defaultSelection.folderName, '2025-03-01_00-00-00_${'a' * 24}');
  });

  test('details of the look-alike snapshots', () async {
    await buildLookAlikeGameFolder(await storage(), game);
    final ListReady last =
        (await listing.watch(testConfig(remote: remote()), 'g1').toList()).last
            as ListReady;
    expect(last.detailsComplete, isTrue);
    for (final SnapshotInfo s in last.snapshots) {
      expect(last.details[s.name], const DetailsLoaded(2, 15));
    }
  });

  test('a missing game folder is NoSnapshots(folderMissing)', () async {
    final SnapshotListResult r = await listing.list(
      testConfig(remote: remote()),
      'g1',
    );
    expect((r as NoSnapshots).reason, NoSnapshotsReason.folderMissing);
  });

  test('a missing remote folder is accessLost', () async {
    final SnapshotListResult r = await listing.list(
      testConfig(remote: remote(p.join(tmp.path, 'gone'))),
      'g1',
    );
    final SyncError e = (r as ListingFailed).error;
    expect(e.kind, SyncErrorKind.accessLost);
    expect(e.accessLost, isNotNull);
  });

  test('the listing writes nothing into the remote folder', () async {
    await buildLookAlikeGameFolder(await storage(), game);
    List<String> snapshot() =>
        tmp
            .listSync(recursive: true)
            .map((FileSystemEntity e) => e.path)
            .toList()
          ..sort();
    final List<String> before = snapshot();
    await listing.watch(testConfig(remote: remote()), 'g1').toList();
    expect(snapshot(), before);
  });

  test('10,000 files in 5 snapshots on a temporary folder', () async {
    final List<BigSnapshot> expected = await buildBigTree(
      await storage(),
      game,
      parallel: 4,
    );
    final ListReady last =
        (await listing.watch(testConfig(remote: remote()), 'g1').toList()).last
            as ListReady;
    expect(last.detailsComplete, isTrue);
    expect(last.snapshots.map((SnapshotInfo s) => s.folderName), <String>[
      for (final BigSnapshot b in expected) b.name,
    ]);
    for (final BigSnapshot b in expected) {
      expect(
        last.details[SnapshotName.tryParse(b.name)!],
        DetailsLoaded(b.files, b.bytes),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}

class _NoSecrets extends FakeSecretStore {}
