import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/config_migrations.dart';
import 'package:save_sync/data/json_config_repository.dart';
import 'package:save_sync/domain/config_repository.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/domain/models/remote.dart';

const String v1File = '''
{
  "schemaVersion": 1,
  "device": {"deviceName": "deck"},
  "remotes": [
    {"id": "r1", "type": "webdav", "name": "NAS", "url": "https://nas.local/dav",
     "basePath": "Saves", "username": "me"},
    {"id": "r2", "type": "storageFolder", "name": "SSD", "folder": "/mnt/ssd"}
  ],
  "games": [
    {"id": "g1", "label": "Hades", "remoteId": "r1", "targetFolder": "/home/deck/h"}
  ]
}
''';

void main() {
  late Directory dir;
  File cfg() => File('${dir.path}/config.json');

  setUp(() => dir = Directory.systemTemp.createTempSync('migrate_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('the table migrates every version up to the current one', () {
    for (int v = 1; v < JsonConfigRepository.currentSchemaVersion; v++) {
      expect(configMigrations.containsKey(v), isTrue, reason: 'from $v');
    }
    expect(JsonConfigRepository.currentSchemaVersion, 3);
  });

  test('a version 1 file migrates, keeps every field and a .v1.bak', () async {
    cfg().writeAsStringSync(v1File);
    final AppConfig c = await JsonConfigRepository(dir).load();

    expect(c.device.deviceName, 'deck');
    expect(c.games.single.remoteId, 'r1');
    final WebDavRemote dav = c.remotes.first as WebDavRemote;
    expect(dav.url, 'https://nas.local/dav');
    expect(dav.basePath, 'Saves');
    expect(dav.username, 'me');
    expect(dav.plainHttpConfirmedFor, isNull);
    expect(dav.trustedCertificate, isNull);
    expect((c.remotes[1] as StorageFolderRemote).folder, '/mnt/ssd');

    final Map<String, Object?> written =
        jsonDecode(cfg().readAsStringSync()) as Map<String, Object?>;
    expect(written['schemaVersion'], 3);
    final Map<String, Object?> r1 =
        (written['remotes']! as List<Object?>).first! as Map<String, Object?>;
    expect(r1.containsKey('plainHttpConfirmedFor'), isTrue);
    expect(r1.containsKey('trustedCertificate'), isTrue);
    expect(File('${dir.path}/config.json.v1.bak').readAsStringSync(), v1File);

    // A second load reads version 2 as it is.
    expect(await JsonConfigRepository(dir).load(), c);
  });

  test('a version 1 file gets lastPush: null on every game', () async {
    cfg().writeAsStringSync(v1File);
    await JsonConfigRepository(dir).load();
    final Map<String, Object?> written =
        jsonDecode(cfg().readAsStringSync()) as Map<String, Object?>;
    final Map<Object?, Object?> g =
        (written['games']! as List<Object?>).single! as Map;
    expect(g.containsKey('lastPush'), isTrue);
    expect(g['lastPush'], isNull);
  });

  test('a version 2 file migrates to 3 and keeps a .v2.bak', () async {
    cfg().writeAsStringSync(
      '{"schemaVersion": 2, "device": {"deviceName": "deck"}, "remotes": [], '
      '"games": [{"id":"g1","label":"Hades","remoteId":"r1","targetFolder":"/h"}]}',
    );
    final AppConfig c = await JsonConfigRepository(dir).load();
    expect(c.games.single.lastPush, isNull);
    expect(File('${dir.path}/config.json.v2.bak').existsSync(), isTrue);
    expect((jsonDecode(cfg().readAsStringSync()) as Map)['schemaVersion'], 3);
  });

  test('a version 2 file round-trips the trust fields', () async {
    final WebDavRemote pinned =
        const WebDavRemote(
          id: 'r1',
          name: 'NAS',
          url: 'https://nas.local:5006/',
          username: 'me',
        ).trustCertificate(
          CertificateInfo(
            sha256: 'cd' * 32,
            subject: '/CN=nas',
            issuer: '/CN=nas',
            notBefore: DateTime.utc(2025),
            notAfter: DateTime.utc(2027),
          ),
        );
    final WebDavRemote http = const WebDavRemote(
      id: 'r2',
      name: 'Old NAS',
      url: 'http://old.local/',
      username: 'me',
    ).confirmPlainHttp();
    final AppConfig c = AppConfig(remotes: <Remote>[pinned, http]);
    await JsonConfigRepository(dir).save(c);
    expect(await JsonConfigRepository(dir).load(), c);
    expect(File('${dir.path}/config.json.v1.bak').existsSync(), isFalse);
  });

  test('a version 1 app refuses a version 2 file and leaves it', () async {
    await JsonConfigRepository(dir).save(
      AppConfig(
        remotes: const <Remote>[
          WebDavRemote(id: 'r', name: 'n', url: 'https://h/', username: 'u'),
        ],
      ),
    );
    final String before = cfg().readAsStringSync();
    final JsonConfigRepository old = JsonConfigRepository(
      dir,
      schemaVersion: 1,
      migrations: const {},
    );
    await expectLater(old.load(), throwsA(isA<ConfigTooNewException>()));
    expect(cfg().readAsStringSync(), before);
  });

  test(
    'a migrated file with a bad field is kept as corrupt, not a crash',
    () async {
      const String bad =
          '{"schemaVersion": 1, "remotes": [{"id": "r", "type": "webdav", '
          '"name": "n", "username": "u"}]}';
      cfg().writeAsStringSync(bad);
      final JsonConfigRepository repo = JsonConfigRepository(
        dir,
        now: () => DateTime.utc(2025, 1, 2, 3, 4, 5),
      );
      expect(await repo.load(), AppConfig.empty);
      expect(
        File('${dir.path}/config.json.corrupt-20250102T030405Z').existsSync(),
        isTrue,
      );
      expect(File('${dir.path}/config.json.v1.bak').readAsStringSync(), bad);
    },
  );

  group('migrateV1ToV2 on odd shapes', () {
    final List<(String, Map<String, Object?>)> same =
        <(String, Map<String, Object?>)>[
          ('no remotes', <String, Object?>{'schemaVersion': 1}),
          ('remotes is not a list', <String, Object?>{'remotes': 'x'}),
          ('remotes is null', <String, Object?>{'remotes': null}),
        ];
    for (final (String desc, Map<String, Object?> doc) in same) {
      test('$desc: unchanged', () => expect(migrateV1ToV2(doc), doc));
    }

    test('entries that are not WebDAV objects pass through', () {
      final List<Object?> remotes = <Object?>[
        'text',
        3,
        null,
        <String, Object?>{'type': 'storageFolder', 'id': 's'},
        <String, Object?>{'id': 'no type'},
      ];
      final Map<String, Object?> out = migrateV1ToV2(<String, Object?>{
        'remotes': remotes,
      });
      expect(out['remotes'], remotes);
    });

    test('existing keys of a WebDAV remote win over the defaults', () {
      final Map<String, Object?> out = migrateV1ToV2(<String, Object?>{
        'remotes': <Object?>[
          <String, Object?>{
            'type': 'webdav',
            'plainHttpConfirmedFor': 'http://h:80',
          },
        ],
      });
      final Map<String, Object?> r =
          (out['remotes']! as List<Object?>).single! as Map<String, Object?>;
      expect(r['plainHttpConfirmedFor'], 'http://h:80');
      expect(r.containsKey('trustedCertificate'), isTrue);
    });

    test('the input is not modified', () {
      final Map<String, Object?> doc = <String, Object?>{
        'remotes': <Object?>[
          <String, Object?>{'type': 'webdav'},
        ],
      };
      final String before = jsonEncode(doc);
      migrateV1ToV2(doc);
      expect(jsonEncode(doc), before);
    });
  });

  test('another instance writing version 2 between the read and the backup '
      'does not spoil the backup (review)', () async {
    cfg().writeAsStringSync(v1File);
    final String v2 = jsonEncode(<String, Object?>{
      'schemaVersion': 2,
      'device': <String, Object?>{'deviceName': 'other'},
    });
    final _RaceOverrides o = _RaceOverrides(cfg().path, v2);
    final AppConfig c = await IOOverrides.runWithIOOverrides(
      () => JsonConfigRepository(dir).load(),
      o,
    );
    expect(o.fired, isTrue);
    expect(c.device.deviceName, 'deck');
    expect(File('${dir.path}/config.json.v1.bak').readAsStringSync(), v1File);
  });
}

/// The first read of [path] returns its content and then writes [after] to
/// it, as a second app instance that migrated in between would.
final class _RaceOverrides extends IOOverrides {
  _RaceOverrides(this.path, this.after);
  final String path;
  final String after;
  bool fired = false;

  @override
  File createFile(String p) {
    final File real = super.createFile(p);
    if (p != path || fired) return real;
    return _RacingFile(real, () {
      fired = true;
      real.writeAsStringSync(after);
    });
  }
}

final class _RacingFile implements File {
  _RacingFile(this._real, this._afterRead);
  final File _real;
  final void Function() _afterRead;

  @override
  String get path => _real.path;

  @override
  Future<bool> exists() => _real.exists();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    final String text = await _real.readAsString(encoding: encoding);
    _afterRead();
    return text;
  }

  @override
  Future<File> copy(String newPath) => _real.copy(newPath);

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw UnimplementedError('_RacingFile: ${i.memberName}');
}
