/// The operation model that push, pull and restore share (spec `push`, PU2,
/// design 2): one operation at a time per game, progress as a stream, cancel,
/// and a result that never throws.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../platform/storage_common.dart';

/// What an operation does. `pull` and `restore` join with their specs.
enum OperationKind { push }

/// Keeps two operations from touching the same game (PU2.1). In memory: a
/// crash leaves nothing stuck, and the journal is what survives a crash
/// (design D11). Operations on different games may run together.
final class OperationCoordinator {
  final Map<String, OperationKind> _busy = <String, OperationKind>{};
  final StreamController<Map<String, OperationKind>> _changes =
      StreamController<Map<String, OperationKind>>.broadcast();

  /// A lease, or null when an operation already runs for [gameId].
  OperationLease? tryBegin(String gameId, OperationKind kind) {
    if (_busy.containsKey(gameId)) return null;
    _busy[gameId] = kind;
    _emit();
    return OperationLease._(this, gameId);
  }

  OperationKind? kindOf(String gameId) => _busy[gameId];

  /// The games that are busy now, and with what. A copy.
  Map<String, OperationKind> get busy =>
      Map<String, OperationKind>.unmodifiable(_busy);

  /// Emits after each change. Broadcast: a listener sees only later changes.
  Stream<Map<String, OperationKind>> get changes => _changes.stream;

  void _release(String gameId) {
    if (_busy.remove(gameId) != null) _emit();
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(busy);
  }
}

final class OperationLease {
  OperationLease._(this._owner, this._gameId);
  final OperationCoordinator _owner;
  final String _gameId;
  bool _released = false;

  /// Safe to call more than once.
  void release() {
    if (_released) return;
    _released = true;
    _owner._release(_gameId);
  }
}

enum OperationPhase {
  scanning,
  preparing,
  uploading,
  verifying,
  finishing,
  cleaningUp,
}

@immutable
final class OperationProgress {
  final OperationPhase phase;
  final int filesDone;
  final int filesTotal;
  final int bytesDone;
  final int bytesTotal;

  const OperationProgress({
    required this.phase,
    this.filesDone = 0,
    this.filesTotal = 0,
    this.bytesDone = 0,
    this.bytesTotal = 0,
  });

  static const OperationProgress start = OperationProgress(
    phase: OperationPhase.scanning,
  );

  OperationProgress copyWith({
    OperationPhase? phase,
    int? filesDone,
    int? filesTotal,
    int? bytesDone,
    int? bytesTotal,
  }) => OperationProgress(
    phase: phase ?? this.phase,
    filesDone: filesDone ?? this.filesDone,
    filesTotal: filesTotal ?? this.filesTotal,
    bytesDone: bytesDone ?? this.bytesDone,
    bytesTotal: bytesTotal ?? this.bytesTotal,
  );

  @override
  bool operator ==(Object other) =>
      other is OperationProgress &&
      other.phase == phase &&
      other.filesDone == filesDone &&
      other.filesTotal == filesTotal &&
      other.bytesDone == bytesDone &&
      other.bytesTotal == bytesTotal;

  @override
  int get hashCode =>
      Object.hash(phase, filesDone, filesTotal, bytesDone, bytesTotal);

  @override
  String toString() =>
      'OperationProgress(${phase.name}, $filesDone/$filesTotal files, '
      '$bytesDone/$bytesTotal bytes)';
}

/// What the body of an operation gets.
final class OperationContext {
  OperationContext._(this._run);
  final OperationRun<Object?> _run;

  /// Cancelled by [OperationRun.cancel].
  CancelToken get cancel => _run._cancel;

  /// Stores [p] as the latest value and emits it unless it is throttled.
  void report(OperationProgress p) => _run._report(p);

  OperationProgress get latest => _run._latest;
}

/// One running operation: watch it, cancel it, wait for its result (PU2.3).
final class OperationRun<R> {
  OperationRun._(this._now, this._minInterval);

  /// Starts [body] at once. [onUnexpected] turns an exception that escapes
  /// [body] into a result, so [result] never completes with an error.
  static OperationRun<R> start<R>(
    Future<R> Function(OperationContext ctx) body, {
    required R Function(Object error, StackTrace stack) onUnexpected,
    DateTime Function()? now,
    Duration minInterval = const Duration(milliseconds: 100),
  }) {
    final OperationRun<R> run = OperationRun<R>._(
      now ?? DateTime.now,
      minInterval,
    );
    final OperationContext ctx = OperationContext._(
      run as OperationRun<Object?>,
    );
    unawaited(run._drive(body, onUnexpected, ctx));
    return run;
  }

  /// A run that is over before it starts, such as a rejected one.
  static OperationRun<R> completed<R>(
    R result, {
    OperationProgress progress = OperationProgress.start,
  }) {
    final OperationRun<R> run = OperationRun<R>._(DateTime.now, Duration.zero);
    run._latest = progress;
    run._finish(result);
    return run;
  }

  final DateTime Function() _now;
  final Duration _minInterval;
  final CancelToken _cancel = CancelToken();
  final StreamController<OperationProgress> _progress =
      StreamController<OperationProgress>.broadcast();
  final Completer<R> _result = Completer<R>();
  OperationProgress _latest = OperationProgress.start;
  OperationProgress? _lastEmitted;
  DateTime? _lastEmitTime;
  bool _done = false;

  Stream<OperationProgress> get progress => _progress.stream;
  OperationProgress get latest => _latest;
  Future<R> get result => _result.future;

  /// Safe at any time, also after the result.
  void cancel() => _cancel.cancel();

  Future<void> _drive(
    Future<R> Function(OperationContext ctx) body,
    R Function(Object, StackTrace) onUnexpected,
    OperationContext ctx,
  ) async {
    R value;
    try {
      value = await body(ctx);
    } catch (e, st) {
      value = onUnexpected(e, st);
    }
    _finish(value);
  }

  void _report(OperationProgress p) {
    if (_done) return;
    final bool phaseChanged = _lastEmitted?.phase != p.phase;
    _latest = p;
    final DateTime t = _now();
    final DateTime? last = _lastEmitTime;
    if (phaseChanged || last == null || t.difference(last) >= _minInterval) {
      _emit(p, t);
    }
  }

  void _emit(OperationProgress p, DateTime t) {
    _lastEmitted = p;
    _lastEmitTime = t;
    if (!_progress.isClosed) _progress.add(p);
  }

  void _finish(R value) {
    if (_done) return;
    _done = true;
    if (_lastEmitted != _latest) _emit(_latest, _now());
    unawaited(_progress.close());
    _result.complete(value);
  }
}
