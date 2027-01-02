/// The migrations of `config.json`, keyed by the version they migrate from.
///
/// Every spec that adds a persisted field adds one entry here and bumps
/// `JsonConfigRepository.currentSchemaVersion` (project-foundation, section
/// 2: "every new persisted field bumps schemaVersion"). An older app then
/// refuses the newer file instead of dropping the new fields on its next save.
///
/// A migration works on the decoded document and returns a new one. It must
/// not throw on unexpected shapes: it leaves them as they are, and the parse
/// that follows decides whether the file is corrupt.
library;

import 'json_config_repository.dart';

const Map<int, ConfigMigration> configMigrations = <int, ConfigMigration>{
  1: migrateV1ToV2,
  2: migrateV2ToV3,
};

/// Spec `webdav-tls`: adds `plainHttpConfirmedFor` and `trustedCertificate`,
/// both null, to every WebDAV remote. Existing keys are kept.
Map<String, Object?> migrateV1ToV2(Map<String, Object?> doc) {
  final Map<String, Object?> out = Map<String, Object?>.of(doc);
  final Object? remotes = doc['remotes'];
  if (remotes is! List) return out;
  out['remotes'] = <Object?>[
    for (final Object? r in remotes)
      if (r is Map && r['type'] == 'webdav')
        <String, Object?>{
          'plainHttpConfirmedFor': null,
          'trustedCertificate': null,
          ...Map<String, Object?>.from(r),
        }
      else
        r,
  ];
  return out;
}

/// Spec `push`: adds `lastPush`, null, to every game that lacks the key.
/// Existing keys are kept.
Map<String, Object?> migrateV2ToV3(Map<String, Object?> doc) {
  final Map<String, Object?> out = Map<String, Object?>.of(doc);
  final Object? games = doc['games'];
  if (games is! List) return out;
  out['games'] = <Object?>[
    for (final Object? g in games)
      if (g is Map)
        <String, Object?>{'lastPush': null, ...Map<String, Object?>.from(g)}
      else
        g,
  ];
  return out;
}
