/// Journal of operations that have started and not yet ended (spec `push`,
/// PU1.3, design 8.1).
///
/// A record is written before an operation changes anything outside the app.
/// If the app dies, the record is still there at the next start, and the
/// startup recovery uses it to clean up. Records hold IDs, folder names of
/// snapshots and phases only: never a password, a URL, a folder locator, a
/// label or a file name.
library;

import 'package:meta/meta.dart';

@immutable
final class JournalRecord {
  /// Random, unique. Used to update and remove the record.
  final String id;

  /// What kind of operation wrote it: `push` now, `pull` later.
  final String kind;
  final String gameId;

  /// UTC.
  final DateTime started;

  /// Kind-specific values. For `push`: `remoteId`, `folder`, `snapshot`,
  /// `phase` (`uploading` or `renaming`).
  final Map<String, String> fields;

  JournalRecord({
    required this.id,
    required this.kind,
    required this.gameId,
    required DateTime started,
    Map<String, String> fields = const <String, String>{},
  }) : started = started.toUtc(),
       fields = Map<String, String>.unmodifiable(fields);

  JournalRecord withFields(Map<String, String> changes) => JournalRecord(
    id: id,
    kind: kind,
    gameId: gameId,
    started: started,
    fields: <String, String>{...fields, ...changes},
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind,
    'game': gameId,
    'started': started.toIso8601String(),
    'fields': fields,
  };

  /// Throws [FormatException] or [TypeError] on a malformed record.
  factory JournalRecord.fromJson(Map<String, Object?> json) {
    final Object? f = json['fields'];
    return JournalRecord(
      id: json['id']! as String,
      kind: json['kind']! as String,
      gameId: json['game']! as String,
      started: DateTime.parse(json['started']! as String),
      fields: f == null
          ? const <String, String>{}
          : Map<String, String>.from(f as Map),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is JournalRecord &&
      other.id == id &&
      other.kind == kind &&
      other.gameId == gameId &&
      other.started == started &&
      _mapEq(other.fields, fields);

  @override
  int get hashCode => Object.hash(id, kind, gameId, started, fields.length);

  static bool _mapEq(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final MapEntry<String, String> e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  @override
  String toString() => 'JournalRecord($kind, $gameId, $fields)';
}

abstract interface class OperationJournal {
  /// Adds or replaces the record with the same ID. Throws when the write
  /// fails, so the caller can stop before it changes anything.
  Future<void> put(JournalRecord record);

  /// Changes fields of an existing record. Throws when the write fails or
  /// the record is missing.
  Future<void> update(String id, Map<String, String> fields);

  /// Removes the record. Never throws.
  Future<void> remove(String id);

  /// All records, oldest first. Never throws; skips records it cannot read.
  Future<List<JournalRecord>> readAll();
}
