import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/config_migrations.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/last_push.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';

void main() {
  final LastPush lp = LastPush(
    snapshot: SnapshotName(DateTime.utc(2025, 1, 2, 3, 4, 5), 'deck'),
    at: DateTime.utc(2025, 1, 2, 3, 5, 0),
  );
  const Game base = Game(
    id: 'g',
    label: 'Hades',
    remoteId: 'r',
    targetFolder: '/t',
  );

  test('a game without lastPush serializes null and reads it back', () {
    expect(base.toJson()['lastPush'], isNull);
    expect(Game.fromJson(base.toJson()), base);
  });

  test('lastPush round trips through JSON text', () {
    final Game g = base.copyWith(lastPush: lp);
    final Map<String, Object?> j =
        jsonDecode(jsonEncode(g.toJson())) as Map<String, Object?>;
    expect(j['lastPush'], <String, Object?>{
      'snapshot': '2025-01-02_03-04-05_deck',
      'at': '2025-01-02T03:05:00.000Z',
    });
    expect(Game.fromJson(j), g);
    expect(Game.fromJson(j).lastPush, lp);
  });

  test('equality includes lastPush', () {
    expect(base.copyWith(lastPush: lp), isNot(base));
  });

  test('copyWith keeps lastPush when not given', () {
    expect(base.copyWith(lastPush: lp).copyWith(label: 'x').lastPush, lp);
  });

  for (final (String, Map<String, Object?>) c
      in <(String, Map<String, Object?>)>[
        ('not an object', <String, Object?>{'lastPush': 3}),
        (
          'bad snapshot',
          <String, Object?>{
            'lastPush': {'snapshot': 'x', 'at': '2025-01-01T00:00:00Z'},
          },
        ),
        (
          'bad time',
          <String, Object?>{
            'lastPush': {'snapshot': '2025-01-02_03-04-05_deck', 'at': 'soon'},
          },
        ),
        (
          'missing at',
          <String, Object?>{
            'lastPush': {'snapshot': '2025-01-02_03-04-05_deck'},
          },
        ),
      ]) {
    test('a malformed lastPush is rejected: ${c.$1}', () {
      expect(
        () => Game.fromJson(<String, Object?>{...base.toJson(), ...c.$2}),
        throwsFormatException,
      );
    });
  }

  group('migrateV2ToV3', () {
    test('adds lastPush: null and keeps every other key', () {
      final Map<String, Object?> out = migrateV2ToV3(<String, Object?>{
        'schemaVersion': 2,
        'device': {'deviceName': 'deck'},
        'games': [
          {'id': 'g', 'label': 'L', 'remoteId': 'r', 'targetFolder': '/t'},
        ],
      });
      final Map<Object?, Object?> g = (out['games']! as List).single as Map;
      expect(g.containsKey('lastPush'), isTrue);
      expect(g['lastPush'], isNull);
      expect(g['label'], 'L');
      expect((out['device']! as Map)['deviceName'], 'deck');
    });

    test('keeps a lastPush that is already there', () {
      final Map<String, Object?> out = migrateV2ToV3(<String, Object?>{
        'games': [
          {
            'id': 'g',
            'lastPush': {'snapshot': 'x'},
          },
        ],
      });
      expect(((out['games']! as List).single as Map)['lastPush'], {
        'snapshot': 'x',
      });
    });

    test('leaves odd shapes alone', () {
      expect(migrateV2ToV3(<String, Object?>{'games': 3}), {'games': 3});
      expect(migrateV2ToV3(<String, Object?>{}), isEmpty);
    });
  });
}
