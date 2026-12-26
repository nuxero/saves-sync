import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';

void main() {
  const dav = WebDavRemote(
    id: 'r1',
    name: 'NAS',
    url: 'https://nas.example/dav',
    basePath: '/saves',
    username: 'me',
  );
  const folder = StorageFolderRemote(
    id: 'r2',
    name: 'SSD',
    folder: '/mnt/ssd/saves',
  );
  const game = Game(
    id: 'g1',
    label: 'Hades',
    remoteId: 'r1',
    targetFolder: '/home/deck/hades',
    keepLastSnapshots: 5,
  );

  group('JSON round trip', () {
    final cases = <(String, Object, Map<String, Object?> Function(Object))>[
      ('WebDavRemote', dav, (o) => (o as Remote).toJson()),
      ('StorageFolderRemote', folder, (o) => (o as Remote).toJson()),
      ('Game', game, (o) => (o as Game).toJson()),
      (
        'Game without limit',
        game.copyWith(label: 'X').copyWith(),
        (o) => (o as Game).toJson(),
      ),
      (
        'DeviceSettings',
        const DeviceSettings(deviceName: 'deck'),
        (o) => (o as DeviceSettings).toJson(),
      ),
      (
        'DeviceSettings unset',
        const DeviceSettings(),
        (o) => (o as DeviceSettings).toJson(),
      ),
    ];
    for (final (desc, value, toJson) in cases) {
      test(desc, () {
        final json =
            jsonDecode(jsonEncode(toJson(value))) as Map<String, Object?>;
        final Object back = switch (value) {
          Remote() => Remote.fromJson(json),
          Game() => Game.fromJson(json),
          _ => DeviceSettings.fromJson(json),
        };
        expect(back, value);
        expect(back.hashCode, value.hashCode);
      });
    }

    test('WebDAV remote without base path', () {
      const r = WebDavRemote(
        id: 'a',
        name: 'n',
        url: 'http://h',
        username: 'u',
      );
      expect(Remote.fromJson(r.toJson()), r);
    });
  });

  group('Remote.fromJson errors', () {
    final cases = <(String, Map<String, Object?>)>[
      ('unknown type', {'id': 'a', 'name': 'n', 'type': 'ftp'}),
      ('missing type', {'id': 'a', 'name': 'n'}),
      ('type is not a string', {'id': 'a', 'name': 'n', 'type': 3}),
      (
        'webdav without url',
        {'id': 'a', 'name': 'n', 'type': 'webdav', 'username': 'u'},
      ),
      (
        'webdav without username',
        {'id': 'a', 'name': 'n', 'type': 'webdav', 'url': 'u'},
      ),
      (
        'storage folder without folder',
        {'id': 'a', 'name': 'n', 'type': 'storageFolder'},
      ),
      (
        'id is a number',
        {'id': 1, 'name': 'n', 'type': 'storageFolder', 'folder': 'f'},
      ),
    ];
    for (final (desc, json) in cases) {
      test(
        desc,
        () => expect(() => Remote.fromJson(json), throwsFormatException),
      );
    }
  });

  group('Game.fromJson', () {
    test('missing optional limit is null', () {
      final g = Game.fromJson({
        'id': 'g',
        'label': 'l',
        'remoteId': 'r',
        'targetFolder': 't',
      });
      expect(g.keepLastSnapshots, isNull);
    });
    test('missing required field throws', () {
      expect(
        () => Game.fromJson({'id': 'g', 'label': 'l', 'remoteId': 'r'}),
        throwsFormatException,
      );
    });
    test('limit of wrong type throws', () {
      expect(
        () => Game.fromJson({
          'id': 'g',
          'label': 'l',
          'remoteId': 'r',
          'targetFolder': 't',
          'keepLastSnapshots': '5',
        }),
        throwsFormatException,
      );
    });
    test('unknown keys are ignored', () {
      final g = Game.fromJson({
        'id': 'g',
        'label': 'l',
        'remoteId': 'r',
        'targetFolder': 't',
        'future': 1,
      });
      expect(g.id, 'g');
    });
  });

  test('games refer to remotes by ID only', () {
    expect(game.remoteId, dav.id);
    expect(game.toJson().containsKey('remote'), isFalse);
  });

  test('no remote JSON contains a password key', () {
    for (final r in <Remote>[dav, folder]) {
      expect(jsonEncode(r.toJson()).toLowerCase(), isNot(contains('password')));
    }
  });

  test('Remote types', () {
    expect(dav.type, RemoteType.webdav);
    expect(folder.type, RemoteType.storageFolder);
  });

  group('AppConfig', () {
    test('round trip', () {
      final c = AppConfig(
        device: const DeviceSettings(deviceName: 'deck'),
        remotes: [dav, folder],
        games: [game],
      );
      expect(
        AppConfig.fromJson(
          jsonDecode(jsonEncode(c.toJson())) as Map<String, Object?>,
        ),
        c,
      );
    });
    test('empty document gives empty config', () {
      expect(AppConfig.fromJson({}), AppConfig.empty);
    });
    test('lists are unmodifiable', () {
      expect(() => AppConfig.empty.games.add(game), throwsUnsupportedError);
    });
    test('wrong section type throws', () {
      expect(() => AppConfig.fromJson({'games': 'x'}), throwsFormatException);
      expect(
        () => AppConfig.fromJson({
          'remotes': [1],
        }),
        throwsFormatException,
      );
    });
    test('equality considers contents', () {
      expect(AppConfig(games: [game]) == AppConfig(games: [game]), isTrue);
      expect(AppConfig(games: [game]) == AppConfig.empty, isFalse);
    });
  });
}
