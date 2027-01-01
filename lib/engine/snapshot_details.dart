/// File count and total size of a snapshot (spec `snapshot-listing`, SL5,
/// design 7).
library;

import 'dart:async';
import 'dart:collection';

import '../domain/operation_log.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'retry.dart';
import 'sync_error.dart';

sealed class SnapshotDetails {
  const SnapshotDetails();
}

/// Not loaded yet.
final class DetailsPending extends SnapshotDetails {
  const DetailsPending();

  @override
  bool operator ==(Object other) => other is DetailsPending;
  @override
  int get hashCode => 1;
}

final class DetailsLoaded extends SnapshotDetails {
  final int fileCount;

  /// Null when the size of any file is unknown.
  final int? totalBytes;
  const DetailsLoaded(this.fileCount, this.totalBytes);

  @override
  bool operator ==(Object other) =>
      other is DetailsLoaded &&
      other.fileCount == fileCount &&
      other.totalBytes == totalBytes;
  @override
  int get hashCode => Object.hash(fileCount, totalBytes);
  @override
  String toString() => 'DetailsLoaded($fileCount, $totalBytes)';
}

/// The snapshot folder, or a folder in it, was deleted during the walk.
final class DetailsGone extends SnapshotDetails {
  const DetailsGone();

  @override
  bool operator ==(Object other) => other is DetailsGone;
  @override
  int get hashCode => 2;
}

final class DetailsFailed extends SnapshotDetails {
  final SyncError error;
  const DetailsFailed(this.error);

  @override
  bool operator ==(Object other) =>
      other is DetailsFailed && other.error == error;
  @override
  int get hashCode => error.hashCode;
  @override
  String toString() => 'DetailsFailed($error)';
}

/// Not walked: an earlier snapshot failed, or the listing was cancelled.
final class DetailsNotLoaded extends SnapshotDetails {
  const DetailsNotLoaded();

  @override
  bool operator ==(Object other) => other is DetailsNotLoaded;
  @override
  int get hashCode => 3;
}

/// Raised inside the walk when a limit of SL5.6 is passed.
final class _TooLarge implements Exception {
  const _TooLarge();
}

/// Walks [snapshot] with `list` and counts files at every depth. Keeps
/// counters only (SL5.8). Never throws: every outcome is a [SnapshotDetails].
///
/// At most [parallel] `list` calls run at once (D9). After the first error
/// no new folder is listed; calls in flight finish.
Future<SnapshotDetails> walkSnapshot(
  RemoteStorage storage,
  RelPath snapshot, {
  CancelToken? cancel,
  int parallel = 3,
  int maxDepth = 64,
  int maxFiles = 100000,
  RetryPolicy policy = const RetryPolicy(),
  Wait? wait,
  OperationLog? log,
}) {
  final Queue<(RelPath, int)> queue = Queue<(RelPath, int)>()
    ..add((snapshot, 0));
  final Completer<SnapshotDetails> done = Completer<SnapshotDetails>();
  int files = 0;
  int bytes = 0;
  bool sizeUnknown = false;
  int active = 0;
  Object? failure;

  // Cancelled by the caller's token or by the first stop-worthy failure, so
  // a worker that waits to retry sends no more requests (SL5.5).
  final CancelToken stop = CancelToken();
  cancel?.whenCancelled.then((_) => stop.cancel());

  // Only gone and tooLarge let the walk of the next snapshot go on, so they
  // must not hide a real failure that a sibling request reports later.
  bool stopWorthy(Object e) =>
      e is! StorageNotFound && e is! _TooLarge && e is! StorageCancelled;

  void finish() {
    if (done.isCompleted) return;
    final Object? f = (cancel?.isCancelled ?? false) && failure != null
        ? const StorageCancelled()
        : failure;
    done.complete(switch (f) {
      null => DetailsLoaded(files, sizeUnknown ? null : bytes),
      StorageNotFound() => const DetailsGone(),
      StorageCancelled() => const DetailsNotLoaded(),
      _TooLarge() => const DetailsFailed(SyncError.tooLarge),
      _ => DetailsFailed(syncErrorOf(f)),
    });
  }

  void pump() {
    if (done.isCompleted) return;
    if (failure == null && (cancel?.isCancelled ?? false)) {
      failure = const StorageCancelled();
    }
    if (failure == null) {
      while (active < parallel && queue.isNotEmpty) {
        final (RelPath folder, int depth) = queue.removeFirst();
        active++;
        () async {
          try {
            final List<RemoteEntry> entries =
                await withRetry<List<RemoteEntry>>(
                  'snapshots.details',
                  () => storage.list(folder, cancel: stop),
                  policy: policy,
                  cancel: stop,
                  log: log,
                  wait: wait ?? (Duration d) => Future<void>.delayed(d),
                );
            for (final RemoteEntry e in entries) {
              if (e.type == EntryType.directory) {
                if (depth + 1 > maxDepth) throw const _TooLarge();
                queue.add((folder.child(e.name), depth + 1));
              } else {
                files++;
                final int? size = e.size;
                if (size == null) {
                  sizeUnknown = true;
                } else {
                  bytes += size;
                }
              }
            }
            if (files > maxFiles) throw const _TooLarge();
          } catch (e) {
            final Object? first = failure;
            if (first == null || (stopWorthy(e) && !stopWorthy(first))) {
              failure = e;
            }
            if (stopWorthy(e)) stop.cancel();
          } finally {
            active--;
            pump();
          }
        }();
        if (failure != null) break;
      }
    }
    if (active == 0 && (failure != null || queue.isEmpty)) finish();
  }

  pump();
  return done.future;
}
