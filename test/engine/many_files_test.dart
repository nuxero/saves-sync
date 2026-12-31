import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/faulty_remote_storage.dart';
import '../fakes/snapshot_trees.dart';
import 'test_support.dart';

void main() {
  test('10,000 files in 5 snapshots: every count and total', () async {
    final FakeRemoteStorage fake = FakeRemoteStorage();
    final RelPath game = RelPath(<String>[testGameFolder]);
    final List<BigSnapshot> expected = await buildBigTree(fake, game);
    final FaultyRemoteStorage s = FaultyRemoteStorage(fake);
    final FakeRemoteOpener opener = FakeRemoteOpener(s);
    final List<SnapshotListState> states = await makeListing(
      opener,
      InMemoryOperationLog(),
    ).watch(testConfig(), 'g1').toList();

    final ListReady last = states.last as ListReady;
    expect(last.detailsComplete, isTrue);
    expect(last.snapshots.map((SnapshotInfo i) => i.folderName), <String>[
      for (final BigSnapshot b in expected) b.name,
    ]);
    int files = 0;
    for (final BigSnapshot b in expected) {
      final SnapshotName n = SnapshotName.tryParse(b.name)!;
      final Object? d = last.details[n];
      expect(d.toString(), 'DetailsLoaded(${b.files}, ${b.bytes})');
      files += b.files;
    }
    expect(files, 10000);

    // One list per folder: the game folder, then per snapshot the snapshot
    // folder and its 20 subfolders.
    expect(s.callsOf(RemoteMethod.list), hasLength(1 + 5 * (1 + 20)));
    expect(s.maxInFlight, lessThanOrEqualTo(3));
    expect(opener.closeCount, 1);
  });
}
