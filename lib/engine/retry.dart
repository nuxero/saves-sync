/// Retry helper (spec `snapshot-listing`, SL3, design 5; R10.3).
library;

import 'dart:async';

import '../domain/operation_log.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';

typedef Wait = Future<void> Function(Duration);

Future<void> _realWait(Duration d) => Future<void>.delayed(d);

/// The waits before each repeat. The number of delays is the number of
/// repeats: the default is 3 repeats, 4 attempts in all (design D3).
final class RetryPolicy {
  const RetryPolicy({
    this.delays = const <Duration>[
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  });

  final List<Duration> delays;
}

/// Runs [call] and runs it again after a [StorageNetworkError], waiting
/// [RetryPolicy.delays] between attempts. After the last attempt the last
/// [StorageNetworkError] is rethrown unchanged. Every other error is
/// rethrown at once (SL3.2). A cancel ends the helper with
/// [StorageCancelled], also during a wait (SL3.3).
///
/// Wrap one call of `RemoteStorage`, not a whole operation (SL3.6). A caller
/// that wraps `upload` must build a fresh stream inside [call].
///
/// A repeated `createFolder`, `rename` or `delete` can report "exists" or
/// "not found" because the first attempt worked (spec `webdav-remote`,
/// design 7.2). The caller must check with `stat`. This helper does not
/// guess.
Future<T> withRetry<T>(
  String operation,
  Future<T> Function() call, {
  RetryPolicy policy = const RetryPolicy(),
  CancelToken? cancel,
  OperationLog? log,
  Wait wait = _realWait,
}) async {
  int repeats = 0;
  while (true) {
    cancel?.throwIfCancelled();
    try {
      return await call();
    } on StorageNetworkError catch (e) {
      if (repeats >= policy.delays.length) rethrow;
      final Duration delay = policy.delays[repeats];
      repeats++;
      await log?.add(
        LogLevel.warning,
        'engine.retry',
        'Repeating after a network error',
        fields: <String, String>{
          'op': operation,
          'attempt': '${repeats + 1}',
          'waitMs': '${delay.inMilliseconds}',
          'error': e.runtimeType.toString(),
        },
      );
      if (cancel == null) {
        await wait(delay);
      } else {
        await Future.any<void>(<Future<void>>[
          wait(delay),
          cancel.whenCancelled,
        ]);
        cancel.throwIfCancelled();
      }
    }
  }
}
