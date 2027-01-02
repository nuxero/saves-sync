/// Remote calls whose repeat can report a wrong answer (spec `push`, design
/// 6.3, D12). `withRetry` repeats a call after a network error. A repeated
/// `createFolder`, `rename` or `delete` can say "exists" or "not found"
/// because the first attempt worked (spec `webdav-remote`, design 7.2). These
/// functions decide with `stat` and never guess. `remote-retention` and `pull`
/// reuse them.
library;

import '../domain/operation_log.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'retry.dart';

/// The retry settings that a caller passes to every call.
final class RetryContext {
  const RetryContext({this.policy = const RetryPolicy(), this.wait, this.log});

  final RetryPolicy policy;
  final Wait? wait;
  final OperationLog? log;

  /// [withRetry] with these settings.
  Future<T> run<T>(
    String operation,
    Future<T> Function() call, {
    CancelToken? cancel,
  }) => withRetry<T>(
    operation,
    call,
    policy: policy,
    cancel: cancel,
    log: log,
    wait: wait ?? (Duration d) => Future<void>.delayed(d),
  );
}

/// Creates [path].
///
/// A `StorageAlreadyExists` after a repeat means the first attempt worked, so
/// it counts as success. On the first attempt it counts as success only when
/// [tolerateExists] is true (a folder inside a partial folder this push made,
/// or a game folder another device made); otherwise it is thrown, because the
/// folder is someone else's.
Future<void> createFolderOnce(
  RemoteStorage storage,
  RelPath path, {
  required bool tolerateExists,
  RetryContext retry = const RetryContext(),
  CancelToken? cancel,
}) {
  int attempts = 0;
  return retry.run<void>('push.createFolder', () async {
    final bool first = attempts++ == 0;
    try {
      await storage.createFolder(path, cancel: cancel);
    } on StorageAlreadyExists {
      if (first && !tolerateExists) rethrow;
    }
  }, cancel: cancel);
}

/// Renames [from] to [to] and decides by `stat` when the reply is doubtful.
///
/// Takes no [CancelToken]: once a rename is on the wire a cancel is too late
/// (design D9). `StorageAlreadyExists` is thrown as is. After a
/// `StorageNotFound` on a repeat, or a `StorageNetworkError` after the last
/// repeat, the rename counts as done only when [to] exists and [from] does
/// not; otherwise the original error is thrown.
Future<void> renameChecked(
  RemoteStorage storage,
  RelPath from,
  RelPath to, {
  RetryContext retry = const RetryContext(),
}) async {
  int attempts = 0;
  Future<bool> done() async {
    try {
      final RemoteEntry? dest = await retry.run<RemoteEntry?>(
        'push.rename',
        () => storage.stat(to),
      );
      if (dest == null) return false;
      final RemoteEntry? src = await retry.run<RemoteEntry?>(
        'push.rename',
        () => storage.stat(from),
      );
      return src == null;
    } catch (_) {
      return false;
    }
  }

  try {
    await retry.run<void>('push.rename', () {
      attempts++;
      return storage.rename(from, to);
    });
  } on StorageNotFound {
    if (attempts > 1 && await done()) return;
    rethrow;
  } on StorageNetworkError {
    if (await done()) return;
    rethrow;
  }
}

/// Deletes [path] with everything in it. `StorageNotFound` counts as done,
/// because the goal is "it is gone". Takes no [CancelToken]: cleanup after a
/// cancel must not be stopped by the cancelled token.
Future<void> deleteTree(
  RemoteStorage storage,
  RelPath path, {
  RetryContext retry = const RetryContext(),
}) async {
  try {
    await retry.run<void>('push.delete', () => storage.delete(path));
  } on StorageNotFound {
    // Gone, which is what was asked.
  }
}
