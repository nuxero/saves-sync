import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/faulty_remote_storage.dart';
import '../fakes/target_trees.dart';
import 'push_harness.dart';

void main() {
  test('10,000 files in 100 folders arrive with every size and byte', () async {
    final PushHarness h = PushHarness(smallTarget: false);
    final int total = buildManyFilesTarget(h.folder, 'target-locator');
    final PushResult r = await h.push();
    expect(r, isA<PushSucceeded>());
    final PushSucceeded ok = r as PushSucceeded;
    expect(ok.files, 10000);
    expect(ok.bytes, total);

    final RelPath snap = h.inGame(h.snapshotName);
    int files = 0;
    int bytes = 0;
    for (final (String name, bool isDir, int? size) in h.fake.tree.list(snap)) {
      expect(isDir, isTrue);
      for (final (String f, bool d, int? s) in h.fake.tree.list(
        snap.child(name),
      )) {
        expect(d, isFalse);
        final int i = int.parse(f.substring(1, f.length - 4));
        expect(s, i % 1000, reason: f);
        expect(
          h.fake.tree.read(snap.child(name).child(f)),
          bytesOf(i, i % 1000),
          reason: f,
        );
        files++;
        bytes += s!;
      }
    }
    expect(files, 10000);
    expect(bytes, total);
    expect(h.faulty.callsOf(RemoteMethod.upload), hasLength(10000));
    // One list per folder for the check, plus the game folder.
    expect(h.faulty.callsOf(RemoteMethod.list), hasLength(102));
    expect(h.faulty.maxInFlight, lessThanOrEqualTo(3));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
