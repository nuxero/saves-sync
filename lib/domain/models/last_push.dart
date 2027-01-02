import 'package:meta/meta.dart';

import 'json_helpers.dart';
import 'snapshot_name.dart';

/// The last successful push of a game (spec `push`, PU1.4, design 10).
@immutable
final class LastPush {
  /// The snapshot that was pushed.
  final SnapshotName snapshot;

  /// UTC time at which the rename of the snapshot finished.
  final DateTime at;

  LastPush({required this.snapshot, required DateTime at}) : at = at.toUtc();

  Map<String, Object?> toJson() => <String, Object?>{
    'snapshot': snapshot.folderName,
    'at': at.toIso8601String(),
  };

  /// Throws [FormatException] on a malformed value.
  factory LastPush.fromJson(Map<String, Object?> json) {
    final SnapshotName? name = SnapshotName.tryParse(
      requireString(json, 'snapshot'),
    );
    if (name == null) {
      throw const FormatException('"snapshot" is not a snapshot name');
    }
    final DateTime? at = DateTime.tryParse(requireString(json, 'at'));
    if (at == null) throw const FormatException('"at" is not a time');
    return LastPush(snapshot: name, at: at);
  }

  @override
  bool operator ==(Object other) =>
      other is LastPush && other.snapshot == snapshot && other.at == at;

  @override
  int get hashCode => Object.hash(snapshot, at);

  @override
  String toString() => 'LastPush($snapshot, $at)';
}
