/// Startup recovery: cleans up after an operation that was killed (spec
/// `push`, PU9, design 8.2). R10.6.
library;

import 'dart:async';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import '../domain/models/game.dart';
import '../domain/models/last_push.dart';
import '../domain/models/remote.dart';
import '../domain/models/snapshot_name.dart';
import '../domain/operation_journal.dart';
import '../domain/operation_log.dart';
import '../domain/rules/snapshot_naming.dart';
import '../platform/remote_opener.dart';
import '../platform/remote_storage.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'operations.dart';
import 'push.dart';
import 'remote_ops.dart';
import 'retry.dart';

enum RecoveryOutcome {
  /// A partial snapshot was deleted.
  cleaned,

  /// The push had worked: the snapshot exists and was recorded.
  completed,

  /// There was nothing to do, or the record could not be used.
  dropped,

  /// The remote could not be reached or used. The record stays; the next
  /// start tries again.
  deferred,

  /// Something that a person should look at. The record stays.
  needsAttention,
}

/// The recovery of one kind of journal record. `pull` adds its own.
abstract interface class RecoveryStep {
  /// The [JournalRecord.kind] it handles.
  String get kind;

  /// What the operation held while it ran, so recovery takes the same lease.
  OperationKind get operation;

  /// Never throws for an ordinary failure: returns [RecoveryOutcome.deferred].
  Future<RecoveryOutcome> recover(JournalRecord record, AppConfig config);
}

final class RecoveryReport {
  RecoveryReport(Map<String, RecoveryOutcome> byRecordId)
    : byRecordId = Map<String, RecoveryOutcome>.unmodifiable(byRecordId);
  final Map<String, RecoveryOutcome> byRecordId;
}

final class StartupRecovery {
  StartupRecovery({
    required this._journal,
    required this._coordinator,
    required List<RecoveryStep> steps,
    required this._log,
  }) : _steps = <String, RecoveryStep>{
         for (final RecoveryStep s in steps) s.kind: s,
       };

  final OperationJournal _journal;
  final OperationCoordinator _coordinator;
  final Map<String, RecoveryStep> _steps;
  final OperationLog _log;

  /// Runs the step of every record in the journal. Never throws.
  Future<RecoveryReport> run(AppConfig config) async {
    final Map<String, RecoveryOutcome> report = <String, RecoveryOutcome>{};
    try {
      final List<JournalRecord> records = await _journal.readAll();
      for (final JournalRecord record in records) {
        report[record.id] = await _one(record, config);
      }
    } catch (e) {
      await _log.add(
        LogLevel.error,
        'recovery',
        'Startup recovery failed',
        fields: <String, String>{'error': e.runtimeType.toString()},
      );
    }
    return RecoveryReport(report);
  }

  Future<RecoveryOutcome> _one(JournalRecord record, AppConfig config) async {
    final RecoveryStep? step = _steps[record.kind];
    if (step == null) {
      await _log.add(
        LogLevel.warning,
        'recovery',
        'No recovery step for a journal record; it stays',
        fields: <String, String>{'kind': record.kind},
      );
      return RecoveryOutcome.deferred;
    }
    final OperationLease? lease = _coordinator.tryBegin(
      record.gameId,
      step.operation,
    );
    if (lease == null) return RecoveryOutcome.deferred;
    RecoveryOutcome outcome;
    try {
      outcome = await step.recover(record, config);
    } catch (e) {
      outcome = RecoveryOutcome.deferred;
      await _log.add(
        LogLevel.error,
        '${record.kind}.recovery',
        'Recovery step failed',
        fields: <String, String>{
          'game': record.gameId,
          'error': e.runtimeType.toString(),
        },
      );
    } finally {
      lease.release();
    }
    final bool done =
        outcome == RecoveryOutcome.cleaned ||
        outcome == RecoveryOutcome.completed ||
        outcome == RecoveryOutcome.dropped;
    if (done) await _journal.remove(record.id);
    await _log.add(
      switch (outcome) {
        RecoveryOutcome.deferred => LogLevel.warning,
        RecoveryOutcome.needsAttention => LogLevel.error,
        _ => LogLevel.info,
      },
      '${record.kind}.recovery',
      'Recovery ended',
      fields: <String, String>{
        'game': record.gameId,
        if (record.fields['snapshot'] != null)
          'snapshot': record.fields['snapshot']!,
        if (record.fields['phase'] != null) 'phase': record.fields['phase']!,
        'outcome': outcome.name,
      },
    );
    return outcome;
  }
}

/// Recovery of a push that was killed (PU9.4). It never deletes a final
/// snapshot folder.
final class PushRecovery implements RecoveryStep {
  PushRecovery({
    required this._opener,
    required this._config,
    required this._log,
    RetryPolicy policy = const RetryPolicy(),
    Wait? wait,
  }) : _retry = RetryContext(policy: policy, wait: wait, log: _log);

  final RemoteOpener _opener;
  final ConfigRepository _config;
  final OperationLog _log;
  final RetryContext _retry;

  @override
  String get kind => pushJournalKind;

  @override
  OperationKind get operation => OperationKind.push;

  @override
  Future<RecoveryOutcome> recover(
    JournalRecord record,
    AppConfig config,
  ) async {
    Game? game;
    for (final Game g in config.games) {
      if (g.id == record.gameId) game = g;
    }
    Remote? remote;
    for (final Remote r in config.remotes) {
      if (r.id == record.fields['remoteId']) remote = r;
    }
    // (a) The game or its remote is gone: nothing to clean for the user.
    if (game == null || remote == null) return RecoveryOutcome.dropped;

    final SnapshotName? name = SnapshotName.tryParse(
      record.fields['snapshot'] ?? '',
    );
    final RelPath gameFolder;
    try {
      gameFolder = RelPath(<String>[record.fields['folder'] ?? '']);
    } on ArgumentError {
      return RecoveryOutcome.dropped;
    }
    if (name == null) return RecoveryOutcome.dropped;
    final RelPath partial = gameFolder.child(
      PartialSnapshot.folderNameFor(name),
    );
    final RelPath finalPath = gameFolder.child(name.folderName);
    final bool renaming = record.fields['phase'] == phaseRenaming;

    final RemoteHandle handle;
    try {
      handle = _opener.open(remote);
    } catch (_) {
      return RecoveryOutcome.deferred;
    }
    try {
      final RemoteStorage storage = handle.storage;
      final RemoteEntry? partialEntry;
      final RemoteEntry? finalEntry;
      try {
        partialEntry = await _statOrNull(storage, partial);
        finalEntry = await _statOrNull(storage, finalPath);
      } on StorageException {
        // Network, password, trust or access: the user fixes it, and the
        // next start tries again (PU9.5).
        return RecoveryOutcome.deferred;
      }

      // (c) The rename happened: the push worked.
      if (renaming && finalEntry != null && partialEntry == null) {
        await _recordLastPush(game.id, name);
        return RecoveryOutcome.completed;
      }
      // (f) Both exist after the rename began: the final folder may be cut
      // short on a server whose move is not atomic. Change nothing.
      if (renaming && finalEntry != null && partialEntry != null) {
        return RecoveryOutcome.needsAttention;
      }
      // (d), (g) A partial exists: delete it. The final folder is never
      // touched; with the phase `uploading` it is not ours.
      if (partialEntry != null) {
        try {
          await deleteTree(storage, partial, retry: _retry);
        } on StorageException {
          return RecoveryOutcome.deferred;
        }
        return RecoveryOutcome.cleaned;
      }
      // (e) Neither exists, or only a final folder that is not ours.
      return RecoveryOutcome.dropped;
    } finally {
      handle.close();
    }
  }

  Future<RemoteEntry?> _statOrNull(RemoteStorage s, RelPath p) async {
    try {
      return await _retry.run<RemoteEntry?>('push.recovery', () => s.stat(p));
    } on StorageNotFound {
      return null;
    }
  }

  /// Sets `Game.lastPush` when the recorded one is older (or none).
  Future<void> _recordLastPush(String gameId, SnapshotName name) async {
    try {
      await _config.update((AppConfig c) {
        return c.copyWith(
          games: <Game>[
            for (final Game g in c.games)
              if (g.id == gameId &&
                  (g.lastPush == null ||
                      g.lastPush!.snapshot.compareTo(name) < 0))
                g.copyWith(
                  lastPush: LastPush(snapshot: name, at: name.timestamp),
                )
              else
                g,
          ],
        );
      });
    } catch (e) {
      await _log.add(
        LogLevel.warning,
        'push.recovery',
        'The last push could not be saved',
        fields: <String, String>{
          'game': gameId,
          'error': e.runtimeType.toString(),
        },
      );
    }
  }
}
