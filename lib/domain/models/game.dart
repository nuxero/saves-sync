import 'package:meta/meta.dart';

import 'json_helpers.dart';
import 'last_push.dart';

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

  /// The last successful push from this device, or null (spec `push`).
  final LastPush? lastPush;

  const Game({
    required this.id,
    required this.label,
    required this.remoteId,
    required this.targetFolder,
    this.keepLastSnapshots,
    this.lastPush,
  });

  Game copyWith({
    String? label,
    String? remoteId,
    String? targetFolder,
    int? keepLastSnapshots,
    LastPush? lastPush,
  }) => Game(
    id: id,
    label: label ?? this.label,
    remoteId: remoteId ?? this.remoteId,
    targetFolder: targetFolder ?? this.targetFolder,
    keepLastSnapshots: keepLastSnapshots ?? this.keepLastSnapshots,
    lastPush: lastPush ?? this.lastPush,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    'remoteId': remoteId,
    'targetFolder': targetFolder,
    'keepLastSnapshots': keepLastSnapshots,
    'lastPush': lastPush?.toJson(),
  };

  factory Game.fromJson(Map<String, Object?> json) => Game(
    id: requireString(json, 'id'),
    label: requireString(json, 'label'),
    remoteId: requireString(json, 'remoteId'),
    targetFolder: requireString(json, 'targetFolder'),
    keepLastSnapshots: optionalInt(json, 'keepLastSnapshots'),
    lastPush: json['lastPush'] == null
        ? null
        : LastPush.fromJson(asObject(json['lastPush'], 'lastPush')),
  );

  @override
  bool operator ==(Object other) =>
      other is Game &&
      other.id == id &&
      other.label == label &&
      other.remoteId == remoteId &&
      other.targetFolder == targetFolder &&
      other.keepLastSnapshots == keepLastSnapshots &&
      other.lastPush == lastPush;

  @override
  int get hashCode => Object.hash(
    id,
    label,
    remoteId,
    targetFolder,
    keepLastSnapshots,
    lastPush,
  );

  @override
  String toString() => 'Game($id, $label)';
}
