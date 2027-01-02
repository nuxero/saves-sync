import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';
import 'package:save_sync/engine/push_plan.dart';
import 'package:save_sync/engine/sync_error.dart';
import 'package:save_sync/platform/folder_access.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_folder_access.dart';
import '../fakes/fake_tree.dart';
import '../fakes/target_trees.dart';

const FolderRef root = FolderRef('t');
RelPath p(String s) => RelPath(s.split('/'));

/// A folder access whose entries have no size.
class _NoSizes extends FakeFolderAccess {
  _NoSizes({this.statSizes = true});
  final bool statSizes;
  int stats = 0;

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) => super
      .walk(root, cancel: cancel)
      .map((FolderEntry e) => FolderEntry(path: e.path, type: e.type));

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) async {
    stats++;
    final FolderEntry? e = await super.stat(root, path);
    if (e == null || statSizes) return e;
    return FolderEntry(path: e.path, type: e.type);
  }
}

void main() {
  test(
    'plan holds folders parents first, files, sizes and the total',
    () async {
      final FakeFolderAccess fa = FakeFolderAccess();
      final Map<String, Uint8List> files = buildSmallTarget(fa, 't');
      final PushPlan plan = await scanTarget(fa, root);
      expect(plan.files, hasLength(files.length));
      expect(
        plan.totalBytes,
        files.values.fold<int>(0, (int a, Uint8List b) => a + b.length),
      );
      for (final PlannedFile f in plan.files) {
        expect(files[f.path.toString()]!.length, f.size);
      }
      final List<String> folders = plan.folders
          .map((RelPath r) => '$r')
          .toList();
      expect(
        folders,
        containsAll(<String>['empty', 'slots/deep/deeper', '名前']),
      );
      expect(folders.indexOf('slots'), lessThan(folders.indexOf('slots/deep')));
      expect(
        folders.indexOf('slots/deep'),
        lessThan(folders.indexOf('slots/deep/deeper')),
      );
      expect(plan.hasFiles, isTrue);
    },
  );

  test('an empty target has no files and no folders', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    fa.roots['t'] = FakeTree();
    final PushPlan plan = await scanTarget(fa, root);
    expect(plan.hasFiles, isFalse);
    expect(plan.folders, isEmpty);
    expect(plan.totalBytes, 0);
  });

  test('a target with only empty folders has folders and no files', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    fa.roots['t'] = FakeTree()
      ..createFolder(p('a'))
      ..createFolder(p('a/b'));
    final PushPlan plan = await scanTarget(fa, root);
    expect(plan.hasFiles, isFalse);
    expect(plan.folders, hasLength(2));
  });

  test('a file with no size gets it from stat', () async {
    final _NoSizes fa = _NoSizes();
    buildSmallTarget(fa, 't');
    final PushPlan plan = await scanTarget(fa, root);
    expect(fa.stats, plan.files.length);
    expect(
      plan.files.firstWhere((PlannedFile f) => '${f.path}' == 'zero.bin').size,
      0,
    );
  });

  test('a size that stat cannot give fails with sizeUnknown', () async {
    final _NoSizes fa = _NoSizes(statSizes: false);
    buildSmallTarget(fa, 't');
    await expectLater(
      scanTarget(fa, root),
      throwsA(
        isA<PushAbort>().having(
          (PushAbort e) => e.error,
          'error',
          SyncError.sizeUnknown,
        ),
      ),
    );
  });

  test('too many files fails with tooLarge', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    buildManyFilesTarget(fa, 't', files: 30, perFolder: 10);
    await expectLater(
      scanTarget(fa, root, limits: const PushLimits(maxFiles: 29)),
      throwsA(
        isA<PushAbort>().having(
          (PushAbort e) => e.error.kind,
          'kind',
          SyncErrorKind.tooLarge,
        ),
      ),
    );
    // Exactly at the limit is fine.
    expect(
      (await scanTarget(
        fa,
        root,
        limits: const PushLimits(maxFiles: 30),
      )).files,
      hasLength(30),
    );
  });

  test('too deep fails with tooLarge, at the limit it passes', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    final FakeTree t = fa.roots['t'] = FakeTree();
    t.createFolder(p('a'));
    t.createFolder(p('a/b'));
    t.createFolder(p('a/b/c'));
    await expectLater(
      scanTarget(fa, root, limits: const PushLimits(maxDepth: 2)),
      throwsA(isA<PushAbort>()),
    );
    expect(
      (await scanTarget(
        fa,
        root,
        limits: const PushLimits(maxDepth: 3),
      )).folders,
      hasLength(3),
    );
  });

  test('lost access is thrown as StorageAccessLost', () async {
    final FakeFolderAccess fa = FakeFolderAccess()..lostAccess.add('t');
    await expectLater(scanTarget(fa, root), throwsA(isA<StorageAccessLost>()));
  });

  test('a cancelled token ends the scan', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    buildSmallTarget(fa, 't');
    final CancelToken c = CancelToken()..cancel();
    await expectLater(
      scanTarget(fa, root, cancel: c),
      throwsA(isA<StorageCancelled>()),
    );
  });

  test('the scan reads no file contents', () async {
    final FakeFolderAccess fa = FakeFolderAccess();
    buildSmallTarget(fa, 't');
    int reads = 0;
    final FolderReader counting = _Counting(fa, () => reads++);
    await scanTarget(counting, root);
    expect(reads, 0);
  });
}

class _Counting implements FolderReader {
  _Counting(this.inner, this.onRead);
  final FolderReader inner;
  final void Function() onRead;
  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) =>
      inner.walk(root, cancel: cancel);
  @override
  Future<List<FolderEntry>> list(
    FolderRef r,
    RelPath f, {
    CancelToken? cancel,
  }) => inner.list(r, f, cancel: cancel);
  @override
  Stream<List<int>> openRead(FolderRef r, RelPath f) {
    onRead();
    return inner.openRead(r, f);
  }

  @override
  Future<FolderEntry?> stat(FolderRef r, RelPath p) => inner.stat(r, p);
  @override
  Future<int?> freeSpace(FolderRef r) => inner.freeSpace(r);
  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) =>
      throw UnimplementedError();
}
