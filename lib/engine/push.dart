/// Push: copies a game's target folder to its remote as a new snapshot (spec
/// `push`, PU2 to PU10, design 5 to 7). R4.
library;

import 'dart:async';
import 'dart:math';

import 'package:meta/meta.dart';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import '../domain/models/game.dart';
import '../domain/models/last_push.dart';
import '../domain/models/remote.dart';
import '../domain/models/snapshot_name.dart';
import '../domain/operation_journal.dart';
import '../domain/operation_log.dart';
import '../domain/rules/folder_overlap.dart';
import '../domain/rules/snapshot_naming.dart';
import '../platform/folder_access.dart';
import '../platform/remote_opener.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'game_target.dart';
import 'operations.dart';
import 'push_plan.dart';
import 'push_upload.dart';
import 'push_verify.dart';
import 'remote_ops.dart';
import 'retry.dart';
import 'snapshot_listing.dart';
import 'sync_error.dart';

/// A warning the user must confirm before the push goes on (R4.5, R4.6).
enum PushWarningKind { emptyTarget, clockBehind }

sealed class PushWarning {
  const PushWarning();
  PushWarningKind get kind;
}

/// The target folder holds no file (design D8).
final class EmptyTargetWarning extends PushWarning {
  const EmptyTargetWarning();
  @override
  PushWarningKind get kind => PushWarningKind.emptyTarget;
}

/// The newest snapshot on the remote is newer than the push time: a device
/// clock may be wrong.
final class ClockBehindWarning extends PushWarning {
  const ClockBehindWarning({required this.newest, required this.pushTime});
  final SnapshotName newest;
  final DateTime pushTime;
  @override
  PushWarningKind get kind => PushWarningKind.clockBehind;
}

enum PartialCleanupState { notCreated, deleted, failed }

/// What happened to the partial snapshot of a push that did not finish.
@immutable
final class PartialCleanup {
  const PartialCleanup(this.state, [this.error]);
  final PartialCleanupState state;

  /// For [PartialCleanupState.failed].
  final SyncError? error;

  static const PartialCleanup notCreated = PartialCleanup(
    PartialCleanupState.notCreated,
  );
  static const PartialCleanup deleted = PartialCleanup(
    PartialCleanupState.deleted,
  );

  @override
  String toString() => 'PartialCleanup(${state.name})';
}

sealed class PushResult {
  const PushResult();
}

final class PushSucceeded extends PushResult {
  const PushSucceeded({
    required this.snapshot,
    required this.files,
    required this.bytes,
    required this.took,
    required this.recorded,
  });
  final SnapshotName snapshot;
  final int files;
  final int bytes;
  final Duration took;

  /// False when `Game.lastPush` could not be saved (PU10.2).
  final bool recorded;
}

/// At least one warning is not confirmed. Nothing was written (PU2.6).
final class PushNeedsConfirmation extends PushResult {
  PushNeedsConfirmation(Iterable<PushWarning> warnings)
    : warnings = List<PushWarning>.unmodifiable(warnings);
  final List<PushWarning> warnings;
}

final class PushFailed extends PushResult {
  const PushFailed(this.error, this.cleanup);
  final SyncError error;
  final PartialCleanup cleanup;
}

final class PushCancelled extends PushResult {
  const PushCancelled(this.cleanup);
  final PartialCleanup cleanup;
}

/// The push ended before it read or wrote anything that matters: another
/// operation runs, the game or device name is missing, or the folders
/// overlap.
final class PushRejected extends PushResult {
  const PushRejected(this.error);
  final SyncError error;
}

/// Journal phases of a push (design 8.1).
const String phaseUploading = 'uploading';
const String phaseRenaming = 'renaming';

/// The journal kind of a push.
const String pushJournalKind = 'push';

String remoteTypeName(Remote r) => switch (r) {
  WebDavRemote() => 'webdav',
  StorageFolderRemote() => 'storageFolder',
};

final class PushService {
  PushService({
    required this._opener,
    required this._target,
    required this._config,
    required this._journal,
    required this._coordinator,
    required this._log,
    SnapshotListing? listing,
    this._limits = const PushLimits(),
    RetryPolicy policy = const RetryPolicy(),
    Wait? wait,
    DateTime Function()? now,
    this._progressNow,
  }) : _retry = RetryContext(policy: policy, wait: wait, log: _log),
       _now = now ?? DateTime.now,
       _listing =
           listing ??
           SnapshotListing(
             opener: _opener,
             log: _log,
             policy: policy,
             wait: wait,
           );

  final RemoteOpener _opener;
  final FolderReader _target;
  final ConfigRepository _config;
  final OperationJournal _journal;
  final OperationCoordinator _coordinator;
  final OperationLog _log;
  final PushLimits _limits;
  final RetryContext _retry;
  final DateTime Function() _now;
  final DateTime Function()? _progressNow;
  final SnapshotListing _listing;

  /// Starts a push of [gameId] using [config]. Warnings that are not in
  /// [confirmed] come back as [PushNeedsConfirmation]; call again with the
  /// kinds the user confirmed (design D1).
  OperationRun<PushResult> start(
    AppConfig config,
    String gameId, {
    Set<PushWarningKind> confirmed = const <PushWarningKind>{},
  }) {
    final OperationLease? lease = _coordinator.tryBegin(
      gameId,
      OperationKind.push,
    );
    if (lease == null) {
      return OperationRun.completed<PushResult>(
        const PushRejected(SyncError.operationBusy),
      );
    }
    return OperationRun.start<PushResult>(
      (OperationContext ctx) async {
        try {
          return await _execute(ctx, config, gameId, confirmed);
        } finally {
          lease.release();
        }
      },
      onUnexpected: (Object e, StackTrace st) {
        unawaited(
          _log.add(
            LogLevel.error,
            'push',
            'Push failed unexpectedly',
            fields: <String, String>{
              'game': gameId,
              'kind': SyncErrorKind.other.name,
              'error': e.runtimeType.toString(),
            },
          ),
        );
        return PushFailed(
          SyncError(
            SyncErrorKind.other,
            SyncError.otherMessage,
            errorType: e.runtimeType.toString(),
          ),
          PartialCleanup.notCreated,
        );
      },
      now: _progressNow,
    );
  }

  Future<PushResult> _execute(
    OperationContext ctx,
    AppConfig config,
    String gameId,
    Set<PushWarningKind> confirmed,
  ) async {
    final GameTargetResult resolved = resolveGame(config, gameId);
    if (resolved is GameTargetError) return PushRejected(resolved.error);
    final GameTarget t = (resolved as GameTargetFound).target;

    final String? device = config.device.deviceName;
    if (device == null || device.isEmpty) {
      return const PushRejected(SyncError.deviceNameMissing);
    }
    final FolderRef targetRef = FolderRef(t.game.targetFolder);

    // R3.10: before anything is read or written on either folder.
    final Remote remote = t.remote;
    if (remote is StorageFolderRemote) {
      FolderRelation relation;
      try {
        relation = await _target.compare(targetRef, FolderRef(remote.folder));
      } catch (_) {
        relation = FolderRelation.unknown; // R3.11
      }
      if (relation.overlaps) {
        await _log.add(
          LogLevel.error,
          'push',
          'Push refused: the folders overlap',
          fields: <String, String>{
            'game': gameId,
            'kind': SyncErrorKind.foldersOverlap.name,
            'relation': relation.name,
          },
        );
        return PushRejected(
          SyncError.foldersOverlap(
            relation,
            gameLabel: t.game.label,
            remoteName: remote.name,
          ),
        );
      }
    }

    ctx.report(OperationProgress.start);
    final PushPlan plan;
    try {
      plan = await scanTarget(
        _target,
        targetRef,
        limits: _limits,
        cancel: ctx.cancel,
      );
    } on StorageCancelled {
      return await _ended(
        t,
        null,
        const PushCancelled(PartialCleanup.notCreated),
      );
    } catch (e) {
      return await _failedEarly(t, e);
    }
    ctx.report(
      OperationProgress(
        phase: OperationPhase.scanning,
        filesTotal: plan.files.length,
        bytesTotal: plan.totalBytes,
      ),
    );

    final RemoteHandle handle;
    try {
      handle = _opener.open(remote);
    } catch (e) {
      return await _ended(
        t,
        null,
        PushFailed(SyncError.invalidRemote(e), PartialCleanup.notCreated),
      );
    }
    try {
      final SnapshotListResult listing = await _listing.listIn(
        handle.storage,
        t.gameFolder,
        cancel: ctx.cancel,
      );
      switch (listing) {
        case ListingCancelled():
          return await _ended(
            t,
            null,
            const PushCancelled(PartialCleanup.notCreated),
          );
        case ListingFailed(:final SyncError error):
          return await _ended(
            t,
            null,
            PushFailed(error, PartialCleanup.notCreated),
          );
        case SnapshotsFound() || NoSnapshots():
          break;
      }

      final DateTime pushTime = _now().toUtc();
      final SnapshotName name;
      try {
        name = SnapshotName(pushTime, device);
      } on ArgumentError {
        return const PushRejected(SyncError.deviceNameMissing);
      }

      SnapshotName? newest;
      if (listing is SnapshotsFound) {
        newest = listing.snapshots.first.name;
        if (listing.snapshots.any((SnapshotInfo s) => s.name == name)) {
          return await _ended(
            t,
            name,
            const PushFailed(
              SyncError.snapshotExists,
              PartialCleanup.notCreated,
            ),
          );
        }
      }

      final List<PushWarning> warnings = <PushWarning>[
        if (!plan.hasFiles) const EmptyTargetWarning(),
        if (newest != null && newest.timestamp.isAfter(name.timestamp))
          ClockBehindWarning(newest: newest, pushTime: name.timestamp),
      ];
      final bool unconfirmed = warnings.any(
        (PushWarning w) => !confirmed.contains(w.kind),
      );
      if (unconfirmed) {
        await _log.add(
          LogLevel.info,
          'push.confirm',
          'Push needs confirmation',
          fields: <String, String>{
            'game': gameId,
            'warnings': warnings.map((PushWarning w) => w.kind.name).join(','),
          },
        );
        return PushNeedsConfirmation(warnings);
      }

      return await _write(
        ctx,
        handle.storage,
        t,
        plan,
        name,
        gameFolderMissing:
            listing is NoSnapshots &&
            listing.reason == NoSnapshotsReason.folderMissing,
        targetRef: targetRef,
      );
    } finally {
      handle.close();
    }
  }

  Future<PushResult> _failedEarly(GameTarget t, Object e) {
    final SyncError err = e is PushAbort ? e.error : syncErrorOf(e);
    return _ended(t, null, PushFailed(err, PartialCleanup.notCreated));
  }

  Future<PushResult> _write(
    OperationContext ctx,
    RemoteStorage storage,
    GameTarget t,
    PushPlan plan,
    SnapshotName name, {
    required bool gameFolderMissing,
    required FolderRef targetRef,
  }) async {
    final Stopwatch clock = Stopwatch()..start();
    final RelPath partial = t.gameFolder.child(
      PartialSnapshot.folderNameFor(name),
    );
    final RelPath finalPath = t.gameFolder.child(name.folderName);
    final String recordId = _newRecordId();
    bool recorded = false; // the journal record exists
    bool created = false; // this push created the partial folder
    OperationProgress progress = OperationProgress(
      phase: OperationPhase.preparing,
      filesTotal: plan.files.length,
      bytesTotal: plan.totalBytes,
    );
    void report(OperationProgress p) {
      progress = p;
      ctx.report(p);
    }

    await _log.add(
      LogLevel.info,
      'push',
      'Push started',
      fields: <String, String>{
        'game': t.game.id,
        'folder': t.gameFolder.name,
        'remote': remoteTypeName(t.remote),
        'files': '${plan.files.length}',
        'bytes': '${plan.totalBytes}',
        'snapshot': name.folderName,
      },
    );

    try {
      try {
        await _journal.put(
          JournalRecord(
            id: recordId,
            kind: pushJournalKind,
            gameId: t.game.id,
            started: _now(),
            fields: <String, String>{
              'remoteId': t.remote.id,
              'folder': t.gameFolder.name,
              'snapshot': name.folderName,
              'phase': phaseUploading,
            },
          ),
        );
        recorded = true;
      } catch (_) {
        throw const PushAbort(SyncError.journalUnavailable);
      }

      report(progress);
      if (gameFolderMissing) {
        await createFolderOnce(
          storage,
          t.gameFolder,
          tolerateExists: true,
          retry: _retry,
          cancel: ctx.cancel,
        );
      }
      try {
        await createFolderOnce(
          storage,
          partial,
          tolerateExists: false,
          retry: _retry,
          cancel: ctx.cancel,
        );
      } on StorageAlreadyExists {
        // Not ours: another push made it. Leave it alone (PU5.6).
        await _journal.remove(recordId);
        recorded = false;
        return await _ended(
          t,
          name,
          const PushFailed(SyncError.snapshotExists, PartialCleanup.notCreated),
        );
      }
      created = true;
      for (final RelPath f in plan.folders) {
        await createFolderOnce(
          storage,
          RelPath(<String>[...partial.segments, ...f.segments]),
          tolerateExists: true,
          retry: _retry,
          cancel: ctx.cancel,
        );
      }

      report(progress.copyWith(phase: OperationPhase.uploading));
      await uploadAll(
        source: _target,
        sourceRoot: targetRef,
        storage: storage,
        destination: partial,
        files: plan.files,
        parallel: _limits.parallelUploads,
        cancel: ctx.cancel,
        retry: _retry,
        onProgress: (int files, int bytes) => report(
          progress.copyWith(
            phase: OperationPhase.uploading,
            filesDone: files,
            bytesDone: bytes,
          ),
        ),
      );

      report(
        progress.copyWith(
          phase: OperationPhase.verifying,
          filesDone: plan.files.length,
          bytesDone: plan.totalBytes,
        ),
      );
      await verifyPartial(
        storage,
        partial,
        plan,
        parallel: _limits.parallelChecks,
        retry: _retry,
        cancel: ctx.cancel,
      );

      // The last place a cancel counts (design D9).
      ctx.cancel.throwIfCancelled();
      report(progress.copyWith(phase: OperationPhase.finishing));
      try {
        await _journal.update(recordId, <String, String>{
          'phase': phaseRenaming,
        });
      } catch (_) {
        throw const PushAbort(SyncError.journalUnavailable);
      }
      try {
        await renameChecked(storage, partial, finalPath, retry: _retry);
      } on StorageAlreadyExists {
        throw const PushAbort(SyncError.snapshotExists);
      }

      final DateTime endedAt = _now().toUtc();
      final bool saved = await _recordLastPush(t.game.id, name, endedAt);
      await _journal.remove(recordId);
      clock.stop();
      return await _ended(
        t,
        name,
        PushSucceeded(
          snapshot: name,
          files: plan.files.length,
          bytes: plan.totalBytes,
          took: clock.elapsed,
          recorded: saved,
        ),
      );
    } catch (e) {
      final bool cancelled = e is StorageCancelled;
      final SyncError? error = cancelled
          ? null
          : (e is PushAbort ? e.error : syncErrorOf(e));
      PartialCleanup cleanup = PartialCleanup.notCreated;
      if (created) {
        report(progress.copyWith(phase: OperationPhase.cleaningUp));
        try {
          await deleteTree(storage, partial, retry: _retry);
          cleanup = PartialCleanup.deleted;
        } catch (ce) {
          cleanup = PartialCleanup(PartialCleanupState.failed, syncErrorOf(ce));
        }
      }
      if (recorded && cleanup.state != PartialCleanupState.failed) {
        await _journal.remove(recordId);
      }
      return await _ended(
        t,
        name,
        cancelled ? PushCancelled(cleanup) : PushFailed(error!, cleanup),
      );
    }
  }

  /// Sets `Game.lastPush`. Returns false when that was not possible.
  Future<bool> _recordLastPush(
    String gameId,
    SnapshotName name,
    DateTime at,
  ) async {
    bool found = false;
    try {
      await _config.update((AppConfig c) {
        return c.copyWith(
          games: <Game>[
            for (final Game g in c.games)
              if (g.id == gameId)
                () {
                  found = true;
                  return g.copyWith(
                    lastPush: LastPush(snapshot: name, at: at),
                  );
                }()
              else
                g,
          ],
        );
      });
    } catch (e) {
      await _log.add(
        LogLevel.warning,
        'push',
        'The last push could not be saved',
        fields: <String, String>{
          'game': gameId,
          'error': e.runtimeType.toString(),
        },
      );
      return false;
    }
    if (!found) {
      await _log.add(
        LogLevel.warning,
        'push',
        'The last push was not saved: the game is gone',
        fields: <String, String>{'game': gameId},
      );
    }
    return found;
  }

  /// Writes the end entry of the log and returns [result].
  Future<PushResult> _ended(
    GameTarget t,
    SnapshotName? name,
    PushResult result,
  ) async {
    final Map<String, String> base = <String, String>{
      'game': t.game.id,
      'folder': t.gameFolder.name,
      'remote': remoteTypeName(t.remote),
      if (name != null) 'snapshot': name.folderName,
    };
    switch (result) {
      case PushSucceeded():
        await _log.add(
          LogLevel.info,
          'push',
          'Push finished',
          fields: <String, String>{
            ...base,
            'files': '${result.files}',
            'bytes': '${result.bytes}',
            'ms': '${result.took.inMilliseconds}',
            'recorded': '${result.recorded}',
          },
        );
      case PushCancelled():
        await _log.add(
          LogLevel.warning,
          'push',
          'Push cancelled',
          fields: <String, String>{
            ...base,
            'cleanup': result.cleanup.state.name,
          },
        );
      case PushFailed():
        await _log.add(
          LogLevel.error,
          'push',
          'Push failed',
          fields: <String, String>{
            ...base,
            'kind': result.error.kind.name,
            if (result.error.errorType != null)
              'error': result.error.errorType!,
            'cleanup': result.cleanup.state.name,
          },
        );
      case PushNeedsConfirmation() || PushRejected():
        break;
    }
    return result;
  }

  static final Random _random = Random.secure();

  static String _newRecordId() {
    final StringBuffer b = StringBuffer('push-');
    for (int i = 0; i < 8; i++) {
      b.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return b.toString();
  }
}
