import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'fake_folder_access.dart';
import 'fake_remote_storage.dart';
import 'fake_tree.dart';
import 'faulty_remote_storage.dart';
import 'recording_folder_access.dart';
import 'target_trees.dart';

RelPath p(String s) => RelPath(s.split('/'));

void main() {
  group('FakeTree.clone and dump', () {
    test('a clone is deep: changes to either do not reach the other', () {
      final FakeTree a = FakeTree()
        ..createFolder(p('d'))
        ..putFile(p('d/f'), Uint8List.fromList(<int>[1, 2, 3]));
      final FakeTree b = a.clone();
      expect(b.dump(), a.dump());
      b.putFile(p('d/g'), Uint8List(1));
      a.delete(p('d/f'));
      expect(a.dump().keys, <String>['d']);
      expect(b.dump().keys, unorderedEquals(<String>['d', 'd/f', 'd/g']));
      expect(b.read(p('d/f')), <int>[1, 2, 3]);
    });

    test('dump tells folders from files', () {
      final FakeTree t = FakeTree()
        ..createFolder(p('d'))
        ..putFile(p('f'), Uint8List(0));
      expect(t.dump(), <String, List<int>?>{'d': null, 'f': <int>[]});
    });
  });

  group('FaultyRemoteStorage additions', () {
    test('onCall reports before and after, also for a failing call', () async {
      final FaultyRemoteStorage s = FaultyRemoteStorage(FakeRemoteStorage());
      final List<String> seen = <String>[];
      s.onCall = (RecordedCall c, {required bool before}) =>
          seen.add('${before ? 'b' : 'a'}:${c.method.name}');
      s.failOn(RemoteMethod.stat, error: () => const StorageNetworkError('x'));
      await s.list(RelPath.root);
      await expectLater(
        s.stat(RelPath.root),
        throwsA(isA<StorageNetworkError>()),
      );
      expect(seen, <String>['b:list', 'a:list', 'b:stat', 'a:stat']);
    });

    test('cutUpload delivers n bytes and then fails', () async {
      final FakeRemoteStorage inner = FakeRemoteStorage();
      final FaultyRemoteStorage s = FaultyRemoteStorage(inner);
      s.cutUpload(
        p('f'),
        afterBytes: 5,
        first: 1,
        error: () => const StorageNetworkError('cut'),
      );
      Stream<List<int>> data() => Stream<List<int>>.fromIterable(<List<int>>[
        Uint8List(4),
        Uint8List(4),
        Uint8List(4),
      ]);
      await expectLater(
        s.upload(p('f'), data(), length: 12),
        throwsA(isA<StorageNetworkError>()),
      );
      expect(inner.tree.exists(p('f')), isFalse);
      // Only the first upload is cut.
      await s.upload(p('f'), data(), length: 12);
      expect(inner.tree.size(p('f')), 12);
    });

    test('cutUpload with afterBytes at the length fails at the end', () async {
      final FaultyRemoteStorage s = FaultyRemoteStorage(FakeRemoteStorage());
      s.cutUpload(
        p('f'),
        afterBytes: 8,
        error: () => const StorageNetworkError('cut'),
      );
      await expectLater(
        s.upload(p('f'), Stream<List<int>>.value(Uint8List(8)), length: 8),
        throwsA(isA<StorageNetworkError>()),
      );
    });
  });

  group('RecordingFolderAccess', () {
    test('records reads and fails the test on a write', () async {
      final FakeFolderAccess fa = FakeFolderAccess();
      buildSmallTarget(fa, 't');
      final RecordingFolderAccess r = RecordingFolderAccess(fa);
      const FolderRef root = FolderRef('t');
      await r.walk(root).toList();
      await r.stat(root, RelPath.root);
      expect(
        r.compare(root, const FolderRef('u')),
        completion(FolderRelation.disjoint),
      );
      expect(r.calls, containsAll(<String>['walk', 'stat()']));
      expect(r.callsOf('walk'), hasLength(1));
      expect(r.writes, isEmpty);
      expect(() => r.createFolder(root, p('x')), throwsA(isA<TestFailure>()));
      expect(r.writes, <String>['createFolder']);
    });
  });

  group('target trees', () {
    test('the small target has the awkward parts', () {
      final FakeFolderAccess fa = FakeFolderAccess();
      final Map<String, Uint8List> files = buildSmallTarget(fa, 't');
      expect(files.keys, contains('zero.bin'));
      expect(files['zero.bin'], isEmpty);
      expect(files['big.bin']!.length, greaterThan(256 * 1024));
      final Map<String, List<int>?> dump = fa.roots['t']!.dump();
      expect(dump['empty'], isNull);
      expect(dump.containsKey('empty'), isTrue);
      expect(dump['名前/ファイル.dat'], files['名前/ファイル.dat']);
    });

    test('bytesOf is deterministic and seed dependent', () {
      expect(bytesOf(1, 50), bytesOf(1, 50));
      expect(bytesOf(1, 50), isNot(bytesOf(2, 50)));
    });

    test('the many-files target has the files, sizes and total', () {
      final FakeFolderAccess fa = FakeFolderAccess();
      final int total = buildManyFilesTarget(fa, 't', files: 2500);
      final Map<String, List<int>?> d = fa.roots['t']!.dump();
      expect(d.values.where((List<int>? v) => v != null), hasLength(2500));
      expect(d.keys.where((String k) => !k.contains('/')), hasLength(25));
      int sum = 0;
      for (final List<int>? v in d.values) {
        sum += v?.length ?? 0;
      }
      expect(sum, total);
    });
  });
}
