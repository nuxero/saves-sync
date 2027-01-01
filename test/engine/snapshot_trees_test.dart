import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/engine/game_folder.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/fake_remote_storage.dart';
import '../fakes/snapshot_trees.dart';

Future<int> _count(RemoteStorage s, RelPath p) async {
  int n = 0;
  for (final RemoteEntry e in await s.list(p)) {
    n += e.type == EntryType.directory ? await _count(s, p.child(e.name)) : 1;
  }
  return n;
}

void main() {
  test('the look-alike game folder holds every row', () async {
    final FakeRemoteStorage s = FakeRemoteStorage();
    final RelPath game = RelPath(<String>['game']);
    await buildLookAlikeGameFolder(s, game);
    final List<RemoteEntry> entries = await s.list(game);
    expect(entries, hasLength(lookAlikeRows.length));
    final GameFolderContents c = classifyGameFolder(entries);
    expect(c.snapshots, hasLength(rowsOf(NameClass.snapshot).length));
    expect(c.partials, hasLength(rowsOf(NameClass.partial).length));
    expect(c.ignored, rowsOf(NameClass.ignored).length);
  });

  test('portableOnly leaves out names some servers refuse', () async {
    final FakeRemoteStorage s = FakeRemoteStorage();
    final RelPath game = RelPath(<String>['game']);
    await buildLookAlikeGameFolder(s, game, portableOnly: true);
    final int portable = lookAlikeRows.where((NameRow r) => r.portable).length;
    expect(await s.list(game), hasLength(portable));
  });

  test('buildBigTree makes 10,000 files and returns the expectation', () async {
    final FakeRemoteStorage s = FakeRemoteStorage();
    final RelPath game = RelPath(<String>['game']);
    final List<BigSnapshot> exp = await buildBigTree(s, game, parallel: 4);
    expect(exp, hasLength(5));
    expect(exp.first.name.compareTo(exp.last.name), greaterThan(0));
    expect(exp.every((BigSnapshot b) => b.files == 2000), isTrue);
    expect(exp.every((BigSnapshot b) => b.bytes == 999000), isTrue);
    expect(await _count(s, game), 10000);
  });
}
