/// Lists the snapshots of a game and loads file count and size (spec
/// `snapshot-listing`, SL4 to SL8, design 6 to 10).
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../domain/models/app_config.dart';
import '../domain/models/remote.dart';
import '../domain/models/snapshot_name.dart';
import '../domain/operation_log.dart';
import '../platform/remote_opener.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'game_folder.dart';
import 'game_target.dart';
import 'retry.dart';
import 'snapshot_details.dart';
import 'sync_error.dart';

@immutable
final class SnapshotInfo {
  /// UTC time and device name. Formatting in local time belongs to the UI.
  final SnapshotName name;
  const SnapshotInfo(this.name);

  String get folderName => name.folderName;

  @override
  bool operator ==(Object other) => other is SnapshotInfo && other.name == name;
  @override
  int get hashCode => name.hashCode;
  @override
  String toString() => 'SnapshotInfo($folderName)';
}

enum NoSnapshotsReason { folderMissing, empty }

sealed class SnapshotListResult {
  const SnapshotListResult();
}

final class SnapshotsFound extends SnapshotListResult {
  /// Newest first.
  final List<SnapshotInfo> snapshots;
  final int partialCount;
  final int ignoredCount;
  SnapshotsFound(
    List<SnapshotInfo> snapshots, {
    required this.partialCount,
    required this.ignoredCount,
  }) : snapshots = List<SnapshotInfo>.unmodifiable(snapshots);

  SnapshotInfo get defaultSelection => snapshots.first;
}

final class NoSnapshots extends SnapshotListResult {
  final NoSnapshotsReason reason;
  final int partialCount;
  const NoSnapshots(this.reason, {this.partialCount = 0});
}

final class ListingFailed extends SnapshotListResult {
  final SyncError error;
  const ListingFailed(this.error);
}

final class ListingCancelled extends SnapshotListResult {
  const ListingCancelled();
}

sealed class SnapshotListState {
  const SnapshotListState();
}

final class ListLoading extends SnapshotListState {
  const ListLoading();
}

final class ListReady extends SnapshotListState {
  final List<SnapshotInfo> snapshots;
  final SnapshotInfo defaultSelection;
  final int partialCount;
  final int ignoredCount;
  final Map<SnapshotName, SnapshotDetails> details;

  /// True when no snapshot has `pending` details any more.
  final bool detailsComplete;

  ListReady({
    required List<SnapshotInfo> snapshots,
    required this.defaultSelection,
    required this.partialCount,
    required this.ignoredCount,
    required Map<SnapshotName, SnapshotDetails> details,
    required this.detailsComplete,
  }) : snapshots = List<SnapshotInfo>.unmodifiable(snapshots),
       details = Map<SnapshotName, SnapshotDetails>.unmodifiable(details);
}

final class ListEmpty extends SnapshotListState {
  final NoSnapshotsReason reason;
  final int partialCount;
  const ListEmpty(this.reason, {this.partialCount = 0});
}

final class ListFailed extends SnapshotListState {
  final SyncError error;
  const ListFailed(this.error);
}

/// Limits and timing of the details walk. Tests lower them.
final class DetailsLimits {
  const DetailsLimits({
    this.parallel = 3,
    this.maxDepth = 64,
    this.maxFiles = 100000,
  });
  final int parallel;
  final int maxDepth;
  final int maxFiles;
}

final class SnapshotListing {
  SnapshotListing({
    required this._opener,
    required this._log,
    this._policy = const RetryPolicy(),
    this._wait,
    this._limits = const DetailsLimits(),
  });

  final RemoteOpener _opener;
  final OperationLog _log;
  final RetryPolicy _policy;
  final Wait? _wait;
  final DetailsLimits _limits;

  Future<T> _retry<T>(String op, Future<T> Function() call, CancelToken? c) =>
      withRetry<T>(
        op,
        call,
        policy: _policy,
        cancel: c,
        log: _log,
        wait: _wait ?? (Duration d) => Future<void>.delayed(d),
      );

  /// Lists [gameFolder] on an open [storage]. Writes no log entry, so a caller
  /// can use it inside its own operation (design 6.3). Never throws.
  Future<SnapshotListResult> listIn(
    RemoteStorage storage,
    RelPath gameFolder, {
    CancelToken? cancel,
  }) async {
    try {
      final List<RemoteEntry> entries;
      try {
        entries = await _retry<List<RemoteEntry>>(
          'snapshots.list',
          () => storage.list(gameFolder, cancel: cancel),
          cancel,
        );
        // A storage may check the token only before its call (SL6.6).
        cancel?.throwIfCancelled();
      } on StorageNotFound {
        final RemoteEntry? root = await _retry<RemoteEntry?>(
          'snapshots.list',
          () => storage.stat(RelPath.root, cancel: cancel),
          cancel,
        );
        cancel?.throwIfCancelled();
        return root == null
            ? const ListingFailed(SyncError.basePathMissing)
            : const NoSnapshots(NoSnapshotsReason.folderMissing);
      }
      final GameFolderContents c = classifyGameFolder(entries);
      if (c.snapshots.isEmpty) {
        return NoSnapshots(
          NoSnapshotsReason.empty,
          partialCount: c.partials.length,
        );
      }
      return SnapshotsFound(
        <SnapshotInfo>[
          for (final SnapshotName n in c.snapshots) SnapshotInfo(n),
        ],
        partialCount: c.partials.length,
        ignoredCount: c.ignored,
      );
    } on StorageCancelled {
      return const ListingCancelled();
    } catch (e) {
      return ListingFailed(syncErrorOf(e));
    }
  }

  /// The listing without details: resolves the game, opens the remote, lists,
  /// closes the handle and writes the log entry (SL4.10, SL6.6).
  Future<SnapshotListResult> list(
    AppConfig config,
    String gameId, {
    CancelToken? cancel,
  }) async {
    final _Listed l = await _listAndLog(config, gameId, cancel);
    l.handle?.close();
    return l.result;
  }

  Future<_Listed> _listAndLog(
    AppConfig config,
    String gameId,
    CancelToken? cancel,
  ) async {
    final GameTargetResult t = resolveGame(config, gameId);
    if (t is GameTargetError) {
      final SnapshotListResult r = ListingFailed(t.error);
      await _logListing(gameId, null, r);
      return _Listed(r, null, null);
    }
    final GameTarget target = (t as GameTargetFound).target;
    RemoteHandle? handle;
    SnapshotListResult result;
    try {
      cancel?.throwIfCancelled();
      try {
        handle = _opener.open(target.remote);
      } catch (e) {
        result = ListingFailed(SyncError.invalidRemote(e));
        await _logListing(gameId, target, result);
        return _Listed(result, target, null);
      }
      result = await listIn(handle.storage, target.gameFolder, cancel: cancel);
    } on StorageCancelled {
      result = const ListingCancelled();
    } catch (e) {
      result = ListingFailed(syncErrorOf(e));
    }
    await _logListing(gameId, target, result);
    // A cancel during the log write still wins (SL6.6).
    if ((cancel?.isCancelled ?? false) && result is! ListingCancelled) {
      result = const ListingCancelled();
    }
    return _Listed(result, target, handle);
  }

  Future<void> _logListing(
    String gameId,
    GameTarget? target,
    SnapshotListResult r,
  ) {
    final Map<String, String> base = <String, String>{
      'game': gameId,
      if (target != null) 'folder': target.gameFolder.toString(),
      if (target != null) 'remote': _remoteType(target.remote),
    };
    switch (r) {
      case SnapshotsFound():
        return _log.add(
          LogLevel.info,
          'snapshots.list',
          'Listed snapshots',
          fields: <String, String>{
            ...base,
            'result': 'found',
            'snapshots': '${r.snapshots.length}',
            'partials': '${r.partialCount}',
            'ignored': '${r.ignoredCount}',
          },
        );
      case NoSnapshots():
        return _log.add(
          LogLevel.info,
          'snapshots.list',
          'No snapshots',
          fields: <String, String>{
            ...base,
            'result': r.reason.name,
            'snapshots': '0',
            'partials': '${r.partialCount}',
          },
        );
      case ListingFailed():
        return _log.add(
          LogLevel.error,
          'snapshots.list',
          'Listing failed',
          fields: <String, String>{
            ...base,
            'kind': r.error.kind.name,
            if (r.error.errorType != null) 'error': r.error.errorType!,
          },
        );
      case ListingCancelled():
        return _log.add(
          LogLevel.info,
          'snapshots.list',
          'Listing cancelled',
          fields: <String, String>{'game': gameId, 'result': 'cancelled'},
        );
    }
  }

  static String _remoteType(Remote r) => switch (r) {
    WebDavRemote() => 'webdav',
    StorageFolderRemote() => 'storageFolder',
  };

  /// A single-subscription stream of states (SL6). Listening starts the work;
  /// cancelling the subscription cancels it and closes the remote handle. The
  /// stream never carries an error event.
  Stream<SnapshotListState> watch(AppConfig config, String gameId) {
    final CancelToken token = CancelToken();
    late final StreamController<SnapshotListState> ctl;
    ctl = StreamController<SnapshotListState>(
      onListen: () => unawaited(_run(config, gameId, ctl, token)),
      onCancel: token.cancel,
    );
    return ctl.stream;
  }

  Future<void> _run(
    AppConfig config,
    String gameId,
    StreamController<SnapshotListState> ctl,
    CancelToken token,
  ) async {
    RemoteHandle? handle;
    bool listed = false;
    void emit(SnapshotListState s) {
      if (!token.isCancelled && !ctl.isClosed) ctl.add(s);
    }

    try {
      emit(const ListLoading());
      final _Listed l = await _listAndLog(config, gameId, token);
      handle = l.handle;
      switch (l.result) {
        case ListingCancelled():
          return;
        case ListingFailed(:final SyncError error):
          emit(ListFailed(error));
        case NoSnapshots(
          :final NoSnapshotsReason reason,
          :final int partialCount,
        ):
          emit(ListEmpty(reason, partialCount: partialCount));
        case final SnapshotsFound found:
          listed = true;
          await _loadDetails(l.target!, handle!, found, token, emit);
      }
    } catch (e) {
      // Unexpected: it arrives as a state, never as an error event (SL6.4).
      if (!listed) {
        emit(ListFailed(syncErrorOf(e)));
      }
    } finally {
      handle?.close();
      if (!ctl.isClosed) unawaited(ctl.close());
    }
  }

  Future<void> _loadDetails(
    GameTarget target,
    RemoteHandle handle,
    SnapshotsFound found,
    CancelToken token,
    void Function(SnapshotListState) emit,
  ) async {
    final Map<SnapshotName, SnapshotDetails> details =
        <SnapshotName, SnapshotDetails>{
          for (final SnapshotInfo s in found.snapshots)
            s.name: const DetailsPending(),
        };
    ListReady state(bool complete) => ListReady(
      snapshots: found.snapshots,
      defaultSelection: found.defaultSelection,
      partialCount: found.partialCount,
      ignoredCount: found.ignoredCount,
      details: details,
      detailsComplete: complete,
    );

    emit(state(false));
    bool stopped = false;
    for (int i = 0; i < found.snapshots.length; i++) {
      final SnapshotInfo s = found.snapshots[i];
      if (stopped || token.isCancelled) {
        details[s.name] = const DetailsNotLoaded();
        continue;
      }
      final SnapshotDetails d = await walkSnapshot(
        handle.storage,
        target.gameFolder.child(s.folderName),
        cancel: token,
        parallel: _limits.parallel,
        maxDepth: _limits.maxDepth,
        maxFiles: _limits.maxFiles,
        policy: _policy,
        wait: _wait,
        log: _log,
      );
      details[s.name] = d;
      if (d is DetailsFailed && d.error.kind != SyncErrorKind.tooLarge) {
        stopped = true;
      }
      final bool last = i == found.snapshots.length - 1;
      if (!stopped && !last && !token.isCancelled) emit(state(false));
    }
    final bool cancelled = token.isCancelled;
    if (!cancelled) emit(state(true));
    await _logDetails(target, details.values, cancelled);
  }

  Future<void> _logDetails(
    GameTarget target,
    Iterable<SnapshotDetails> all,
    bool cancelled,
  ) {
    int loaded = 0, gone = 0, failed = 0, notLoaded = 0;
    for (final SnapshotDetails d in all) {
      switch (d) {
        case DetailsLoaded():
          loaded++;
        case DetailsGone():
          gone++;
        case DetailsFailed():
          failed++;
        case DetailsNotLoaded() || DetailsPending():
          notLoaded++;
      }
    }
    return _log.add(
      failed > 0 ? LogLevel.warning : LogLevel.info,
      'snapshots.details',
      'Loaded snapshot details',
      fields: <String, String>{
        'game': target.game.id,
        'loaded': '$loaded',
        'gone': '$gone',
        'failed': '$failed',
        'notLoaded': '$notLoaded',
        'cancelled': '$cancelled',
      },
    );
  }
}

final class _Listed {
  _Listed(this.result, this.target, this.handle);
  final SnapshotListResult result;
  final GameTarget? target;
  final RemoteHandle? handle;
}
