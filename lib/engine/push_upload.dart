/// The upload pool of a push (spec `push`, PU6, design 6.2).
library;

import 'dart:async';

import '../platform/folder_access.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'push_plan.dart';
import 'remote_ops.dart';
import 'sync_error.dart';

/// A file at upload time is not the file that was scanned. Not a
/// [StorageException], so `withRetry` rethrows it at once (design D10).
final class _SourceChanged implements Exception {
  const _SourceChanged();
}

/// Wraps the stream of one attempt and counts what it delivers. It sets
/// [changed] when more or fewer bytes than [expected] arrive, or the source
/// file is gone, whatever error the remote adapter reports for the broken
/// stream afterwards.
final class _CountingSource {
  _CountingSource(Stream<List<int>> source, this.expected) {
    stream = source.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (List<int> chunk, EventSink<List<int>> sink) {
          seen += chunk.length;
          if (seen > expected) {
            changed = true;
            sink.addError(const _SourceChanged());
            return;
          }
          sink.add(chunk);
        },
        handleError: (Object e, StackTrace st, EventSink<List<int>> sink) {
          if (e is StorageNotFound) {
            changed = true;
            sink.addError(const _SourceChanged());
          } else {
            sink.addError(e, st);
          }
        },
        handleDone: (EventSink<List<int>> sink) {
          if (seen < expected && !changed) {
            changed = true;
            sink.addError(const _SourceChanged());
          }
          sink.close();
        },
      ),
    );
  }

  final int expected;
  int seen = 0;
  bool changed = false;
  late final Stream<List<int>> stream;
}

/// Called with the files done and the bytes done after each change.
typedef UploadProgress = void Function(int filesDone, int bytesDone);

/// Uploads [files] below [destination], at most [parallel] at once. The
/// folders must exist. Each `upload` is wrapped in `withRetry` with a fresh
/// read stream inside the call (SL3.6). The first failure stops the other
/// uploads through an internal token.
///
/// When it ends with an error, the error is the first of these: a source that
/// changed ([PushAbort] with `sourceChanged`), any other error, the user's
/// cancel ([StorageCancelled]). Returns normally only when every file is
/// uploaded.
Future<void> uploadAll({
  required FolderReader source,
  required FolderRef sourceRoot,
  required RemoteStorage storage,
  required RelPath destination,
  required List<PlannedFile> files,
  required int parallel,
  required CancelToken cancel,
  RetryContext retry = const RetryContext(),
  UploadProgress? onProgress,
}) async {
  final CancelToken stop = CancelToken();
  unawaited(cancel.whenCancelled.then((_) => stop.cancel()));
  final List<int> current = List<int>.filled(files.length, 0);
  int filesDone = 0;
  int bytesDone = 0;
  int next = 0;
  bool sourceChanged = false;
  bool cancelled = false;
  Object? failure;
  StackTrace? failureStack;

  void setBytes(int i, int n) {
    bytesDone += n - current[i];
    current[i] = n;
    onProgress?.call(filesDone, bytesDone);
  }

  Future<void> uploadOne(int i) async {
    final PlannedFile f = files[i];
    final RelPath dest = RelPath(<String>[
      ...destination.segments,
      ...f.path.segments,
    ]);
    await retry.run<void>('push.upload', () async {
      setBytes(i, 0);
      final _CountingSource counter = _CountingSource(
        source.openRead(sourceRoot, f.path),
        f.size,
      );
      try {
        await storage.upload(
          dest,
          counter.stream,
          length: f.size,
          onProgress: (int n) => setBytes(i, n),
          cancel: stop,
        );
      } catch (e) {
        if (counter.changed) throw const _SourceChanged();
        rethrow;
      }
      if (counter.changed) throw const _SourceChanged();
    }, cancel: stop);
    setBytes(i, f.size);
    filesDone++;
    onProgress?.call(filesDone, bytesDone);
  }

  Future<void> worker() async {
    while (!stop.isCancelled && next < files.length) {
      final int i = next++;
      try {
        await uploadOne(i);
      } on _SourceChanged {
        sourceChanged = true;
        stop.cancel();
        return;
      } on StorageCancelled {
        cancelled = true;
        return;
      } catch (e, st) {
        failure ??= e;
        failureStack ??= st;
        stop.cancel();
        return;
      }
    }
  }

  final int workers = files.length < parallel ? files.length : parallel;
  await Future.wait(<Future<void>>[for (int i = 0; i < workers; i++) worker()]);

  if (sourceChanged) throw const PushAbort(SyncError.sourceChanged);
  final Object? f = failure;
  if (f != null) Error.throwWithStackTrace(f, failureStack!);
  if (cancelled || cancel.isCancelled) throw const StorageCancelled();
}
