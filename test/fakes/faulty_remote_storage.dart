import 'dart:async';

import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

enum RemoteMethod { list, createFolder, upload, download, rename, delete, stat }

/// One call that reached the wrapper, in order.
final class RecordedCall {
  final RemoteMethod method;
  final RelPath path;
  const RecordedCall(this.method, this.path);

  @override
  String toString() => '${method.name}($path)';
}

/// Holds matching calls until the test opens it (spec `snapshot-listing`,
/// design 12.1). A held call ends with [StorageCancelled] when its token is
/// cancelled, so a test can check that a cancel reached the call.
final class Gate {
  Gate({this.honorCancel = true});

  /// When false, a cancel does not end the held call: it waits for [open]
  /// and then runs. This is a storage that checks its token only before the
  /// call, as `StorageFolderRemote.stat` does.
  final bool honorCancel;
  final Completer<void> _open = Completer<void>();
  final List<CancelToken?> tokens = <CancelToken?>[];

  /// Number of calls that arrived at the gate.
  int get arrived => tokens.length;

  bool get isOpen => _open.isCompleted;
  void open() {
    if (!_open.isCompleted) _open.complete();
  }

  /// Completes when [count] calls have arrived.
  Future<void> waitForArrivals(int count) async {
    while (arrived < count) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// True when any call that reached the gate got a cancelled token.
  bool get sawCancelledToken =>
      tokens.any((CancelToken? t) => t != null && t.isCancelled);
}

final class _Matcher {
  _Matcher(this.method, this.path, this.under);
  final RemoteMethod method;
  final RelPath? path;
  final bool under;

  bool matches(RemoteMethod m, RelPath p) {
    if (m != method) return false;
    final RelPath? want = path;
    if (want == null) return true;
    if (p == want) return true;
    if (!under || p.segments.length <= want.segments.length) return false;
    for (int i = 0; i < want.segments.length; i++) {
      if (p.segments[i] != want.segments[i]) return false;
    }
    return true;
  }
}

final class _Rule {
  _Rule(this.matcher, this.error, this.attempts);
  final _Matcher matcher;
  final Object Function() error;

  /// 1-based attempt numbers that fail; null means every attempt.
  final bool Function(int attempt)? attempts;
  int seen = 0;
}

final class _GateEntry {
  _GateEntry(this.matcher, this.gate);
  final _Matcher matcher;
  final Gate gate;
}

/// Wraps any [RemoteStorage]: injects failures per method, path and attempt,
/// holds calls behind gates, and records calls and concurrency.
class FaultyRemoteStorage implements RemoteStorage {
  FaultyRemoteStorage(this.inner, {this.yields = 0});

  final RemoteStorage inner;

  /// Event-loop turns each call waits before it runs, so calls overlap.
  final int yields;

  final List<RecordedCall> calls = <RecordedCall>[];
  final List<_Rule> _rules = <_Rule>[];
  final List<_GateEntry> _gates = <_GateEntry>[];
  int inFlight = 0;
  int maxInFlight = 0;

  /// Calls of [method].
  List<RecordedCall> callsOf(RemoteMethod method) => <RecordedCall>[
    for (final RecordedCall c in calls)
      if (c.method == method) c,
  ];

  /// Throws [error] on matching calls. [first] fails the first n matching
  /// calls; [onAttempts] fails the listed 1-based attempts; with neither,
  /// every matching call fails. [under] also matches paths below [path].
  void failOn(
    RemoteMethod method, {
    RelPath? path,
    bool under = false,
    required Object Function() error,
    int? first,
    Set<int>? onAttempts,
  }) {
    bool Function(int)? when;
    if (first != null) {
      when = (int a) => a <= first;
    } else if (onAttempts != null) {
      when = onAttempts.contains;
    }
    _rules.add(_Rule(_Matcher(method, path, under), error, when));
  }

  /// Holds matching calls until the returned gate is opened.
  Gate hold(
    RemoteMethod method, {
    RelPath? path,
    bool under = false,
    bool honorCancel = true,
  }) {
    final Gate g = Gate(honorCancel: honorCancel);
    _gates.add(_GateEntry(_Matcher(method, path, under), g));
    return g;
  }

  /// Returns the token for the inner call: null after a gate that does not
  /// honor cancel, so the inner storage runs even when the token fired.
  Future<CancelToken?> _before(
    RemoteMethod m,
    RelPath p,
    CancelToken? cancel,
  ) async {
    CancelToken? effective = cancel;
    calls.add(RecordedCall(m, p));
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      for (final _GateEntry g in _gates) {
        if (!g.matcher.matches(m, p)) continue;
        g.gate.tokens.add(cancel);
        if (cancel == null || !g.gate.honorCancel) {
          await g.gate._open.future;
          if (!g.gate.honorCancel) effective = null;
        } else {
          await Future.any<void>(<Future<void>>[
            g.gate._open.future,
            cancel.whenCancelled,
          ]);
          cancel.throwIfCancelled();
        }
      }
      for (int i = 0; i < yields; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      for (final _Rule r in _rules) {
        if (!r.matcher.matches(m, p)) continue;
        r.seen++;
        if (r.attempts == null || r.attempts!(r.seen)) throw r.error();
      }
      return effective;
    } catch (_) {
      inFlight--;
      rethrow;
    }
  }

  Future<T> _run<T>(
    RemoteMethod m,
    RelPath p,
    CancelToken? cancel,
    Future<T> Function(CancelToken?) call,
  ) async {
    final CancelToken? effective = await _before(m, p, cancel);
    try {
      return await call(effective);
    } finally {
      inFlight--;
    }
  }

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) => _run(
    RemoteMethod.list,
    path,
    cancel,
    (CancelToken? c) => inner.list(path, cancel: c),
  );

  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) => _run(
    RemoteMethod.createFolder,
    path,
    cancel,
    (CancelToken? c) => inner.createFolder(path, cancel: c),
  );

  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) => _run(
    RemoteMethod.upload,
    path,
    cancel,
    (CancelToken? c) => inner.upload(
      path,
      data,
      length: length,
      onProgress: onProgress,
      cancel: c,
    ),
  );

  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async* {
    await _before(RemoteMethod.download, path, cancel);
    try {
      yield* inner.download(path, onProgress: onProgress, cancel: cancel);
    } finally {
      inFlight--;
    }
  }

  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) => _run(
    RemoteMethod.rename,
    from,
    cancel,
    (CancelToken? c) => inner.rename(from, to, cancel: c),
  );

  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) => _run(
    RemoteMethod.delete,
    path,
    cancel,
    (CancelToken? c) => inner.delete(path, cancel: c),
  );

  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) => _run(
    RemoteMethod.stat,
    path,
    cancel,
    (CancelToken? c) => inner.stat(path, cancel: c),
  );
}

/// A [RemoteOpener] for engine tests. Counts opens and closes.
class FakeRemoteOpener implements RemoteOpener {
  FakeRemoteOpener(this.storage, {this.openError});

  RemoteStorage storage;

  /// Thrown by [open] when set.
  Object? openError;

  final List<Remote> opened = <Remote>[];
  int closeCount = 0;
  int get openCount => opened.length;

  @override
  RemoteHandle open(Remote remote) {
    final Object? e = openError;
    if (e != null) throw e;
    opened.add(remote);
    return _FakeHandle(this);
  }
}

final class _FakeHandle implements RemoteHandle {
  _FakeHandle(this._owner);
  final FakeRemoteOpener _owner;
  bool _closed = false;

  @override
  RemoteStorage get storage => _owner.storage;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _owner.closeCount++;
  }
}
