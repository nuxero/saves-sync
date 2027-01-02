/// Checks a partial snapshot against the plan before it is renamed (spec
/// `push`, PU7.1, design 6.5).
library;

import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'push_plan.dart';
import 'remote_ops.dart';
import 'sync_error.dart';

final class _Expected {
  const _Expected(this.isDir, this.size);
  final bool isDir;
  final int? size;
}

/// Lists every folder of [partial] and compares names, types and, where the
/// listing has one, sizes with [plan]. Throws [PushAbort] with
/// `verifyFailed` and the number of differences, or the storage exception of
/// a `list` that failed for another reason.
Future<void> verifyPartial(
  RemoteStorage storage,
  RelPath partial,
  PushPlan plan, {
  int parallel = 3,
  RetryContext retry = const RetryContext(),
  CancelToken? cancel,
}) async {
  final Map<RelPath, Map<String, _Expected>> expected =
      <RelPath, Map<String, _Expected>>{RelPath.root: <String, _Expected>{}};
  for (final RelPath f in plan.folders) {
    expected.putIfAbsent(f, () => <String, _Expected>{});
  }
  for (final RelPath f in plan.folders) {
    expected[f.parent ?? RelPath.root]![f.name] = const _Expected(true, null);
  }
  for (final PlannedFile f in plan.files) {
    expected[f.path.parent ?? RelPath.root]![f.path.name] = _Expected(
      false,
      f.size,
    );
  }

  final List<RelPath> queue = expected.keys.toList();
  int next = 0;
  int differences = 0;
  Object? failure;
  StackTrace? failureStack;

  Future<void> worker() async {
    while (failure == null && next < queue.length) {
      cancel?.throwIfCancelled();
      final RelPath folder = queue[next++];
      final Map<String, _Expected> want = expected[folder]!;
      final RelPath at = RelPath(<String>[
        ...partial.segments,
        ...folder.segments,
      ]);
      final List<RemoteEntry> got;
      try {
        got = await retry.run<List<RemoteEntry>>(
          'push.verify',
          () => storage.list(at, cancel: cancel),
          cancel: cancel,
        );
      } on StorageNotFound {
        // Its parent's listing already counted the folder itself, except for
        // the partial folder, which has no parent here.
        differences += folder.isRoot && want.isEmpty ? 1 : want.length;
        continue;
      } on StorageOtherError {
        // Not a folder (a file took its place): counted as one difference.
        differences++;
        continue;
      } catch (e, st) {
        failure ??= e;
        failureStack ??= st;
        return;
      }
      final Set<String> seen = <String>{};
      for (final RemoteEntry e in got) {
        final _Expected? w = want[e.name];
        if (w == null || !seen.add(e.name)) {
          differences++;
          continue;
        }
        final bool isDir = e.type == EntryType.directory;
        if (isDir != w.isDir) {
          differences++;
        } else if (!isDir && e.size != null && e.size != w.size) {
          differences++;
        }
      }
      for (final String name in want.keys) {
        if (!seen.contains(name)) differences++;
      }
    }
  }

  final int workers = queue.length < parallel ? queue.length : parallel;
  await Future.wait(<Future<void>>[for (int i = 0; i < workers; i++) worker()]);
  final Object? f = failure;
  if (f != null) Error.throwWithStackTrace(f, failureStack!);
  cancel?.throwIfCancelled();
  if (differences > 0) throw PushAbort(SyncError.verifyFailed(differences));
}
