import 'package:meta/meta.dart';

import 'json_helpers.dart';

/// A user-defined game. It refers to its remote by ID only.
@immutable
final class Game {
  final String id;
  final String label;
  final String remoteId;

  /// Opaque locator of the local target folder (per device).
  final String targetFolder;

  /// Keep the last N snapshots on the remote. Null keeps all.
  final int? keepLastSnapshots;

  const Game({
    required this.id,
    required this.label,
    required this.remoteId,
    required this.targetFolder,
    this.keepLastSnapshots,
  });

  Game copyWith({
    String? label,
    String? remoteId,
    String? targetFolder,
    int? keepLastSnapshots,
  }) => Game(
    id: id,
    label: label ?? this.label,
    remoteId: remoteId ?? this.remoteId,
    targetFolder: targetFolder ?? this.targetFolder,
    keepLastSnapshots: keepLastSnapshots ?? this.keepLastSnapshots,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    'remoteId': remoteId,
    'targetFolder': targetFolder,
    'keepLastSnapshots': keepLastSnapshots,
  };

  factory Game.fromJson(Map<String, Object?> json) => Game(
    id: requireString(json, 'id'),
    label: requireString(json, 'label'),
    remoteId: requireString(json, 'remoteId'),
    targetFolder: requireString(json, 'targetFolder'),
    keepLastSnapshots: optionalInt(json, 'keepLastSnapshots'),
  );

  @override
  bool operator ==(Object other) =>
      other is Game &&
      other.id == id &&
      other.label == label &&
      other.remoteId == remoteId &&
      other.targetFolder == targetFolder &&
      other.keepLastSnapshots == keepLastSnapshots;

  @override
  int get hashCode =>
      Object.hash(id, label, remoteId, targetFolder, keepLastSnapshots);

  @override
  String toString() => 'Game($id, $label)';
}
