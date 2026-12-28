import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/data/json_config_repository.dart';
import 'package:save_sync/domain/config_repository.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('cfg_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  File cfg() => File('${dir.path}/config.json');
  List<String> names() =>
      dir
          .listSync()
          .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
          .toList()
        ..sort();

  final sample = AppConfig(
    device: const DeviceSettings(deviceName: 'deck'),
    remotes: const [
      WebDavRemote(id: 'r1', name: 'NAS', url: 'https://x/dav', username: 'me'),
      StorageFolderRemote(id: 'r2', name: 'SSD', folder: '/mnt/ssd'),
    ],
    games: const [
      Game(id: 'g1', label: 'Hades', remoteId: 'r1', targetFolder: '/t'),
    ],
  );

  test('missing file gives empty config', () async {
    expect(await JsonConfigRepository(dir).load(), AppConfig.empty);
    expect(cfg().existsSync(), isFalse);
  });

  test('save then load round trip, also from a new instance', () async {
    await JsonConfigRepository(dir).save(sample);
    expect(await JsonConfigRepository(dir).load(), sample);
    expect(
      jsonDecode(cfg().readAsStringSync())['schemaVersion'],
      JsonConfigRepository.currentSchemaVersion,
    );
  });

  test('no tmp file is left after a write', () async {
    await JsonConfigRepository(dir).save(sample);
    expect(names(), ['config.json']);
  });

  test('stored file never contains a password key or value', () async {
    await JsonConfigRepository(dir).save(sample);
    expect(cfg().readAsStringSync().toLowerCase(), isNot(contains('password')));
  });

  group('corrupt file', () {
    final cases = <(String, String)>[
      ('not JSON', '{not json'),
      ('truncated', '{"schemaVersion": 1, "games": [{"id"'),
      ('empty file', ''),
      ('top level is a list', '[]'),
      ('missing schemaVersion', '{"games": []}'),
      ('schemaVersion is not an int', '{"schemaVersion": "1"}'),
      ('schemaVersion is zero', '{"schemaVersion": 0}'),
      ('bad game entry', '{"schemaVersion": 1, "games": [{"id": 1}]}'),
      (
        'unknown remote type',
        '{"schemaVersion": 1, "remotes": [{"id":"a","name":"n","type":"ftp"}]}',
      ),
    ];
    for (final (desc, content) in cases) {
      test('$desc: keeps a copy, logs, starts empty', () async {
        cfg().writeAsStringSync(content);
        final log = InMemoryOperationLog();
        final repo = JsonConfigRepository(
          dir,
          log: log,
          now: () => DateTime.utc(2025, 1, 2, 3, 4, 5),
        );
        expect(await repo.load(), AppConfig.empty);
        final copy = File('${dir.path}/config.json.corrupt-20250102T030405Z');
        expect(copy.existsSync(), isTrue);
        expect(copy.readAsStringSync(), content);
        expect((await log.read()).single.operation, 'config.load');
      });
    }

    test('invalid UTF-8 bytes', () async {
      cfg().writeAsBytesSync([0xff, 0xfe, 0x00]);
      expect(await JsonConfigRepository(dir).load(), AppConfig.empty);
      expect(names().where((n) => n.contains('corrupt')), hasLength(1));
    });

    test(
      'if the copy cannot be made, loading fails and the original is untouched',
      () async {
        cfg().writeAsStringSync('garbage');
        // A folder where the copy should go makes the copy fail.
        Directory('${dir.path}/config.json.corrupt-20250102T030405Z')
            .createSync();
        final repo = JsonConfigRepository(
          dir,
          now: () => DateTime.utc(2025, 1, 2, 3, 4, 5),
        );
        await expectLater(repo.load(), throwsA(isA<FileSystemException>()));
        await expectLater(
          repo.update((c) => sample),
          throwsA(isA<FileSystemException>()),
        );
        expect(cfg().readAsStringSync(), 'garbage');
      },
    );

    test('a later save replaces the corrupt file and keeps the copy', () async {
      cfg().writeAsStringSync('garbage');
      final repo = JsonConfigRepository(dir);
      await repo.load();
      await repo.save(sample);
      expect(await repo.load(), sample);
      expect(names().where((n) => n.contains('corrupt')), hasLength(1));
    });
  });

  group('schema version', () {
    test('newer version throws and leaves the file untouched', () async {
      const text = '{"schemaVersion": 99, "future": true}';
      cfg().writeAsStringSync(text);
      final repo = JsonConfigRepository(dir);
      await expectLater(repo.load(), throwsA(isA<ConfigTooNewException>()));
      await expectLater(
        repo.update((c) => c),
        throwsA(isA<ConfigTooNewException>()),
      );
      expect(cfg().readAsStringSync(), text);
      expect(names(), ['config.json']);
    });

    test('older version is migrated, backed up and written back', () async {
      cfg().writeAsStringSync(
        '{"schemaVersion": 1, "device": {"deviceName": "old"}}',
      );
      final repo = JsonConfigRepository(
        dir,
        schemaVersion: 2,
        migrations: {
          1: (doc) => {
            ...doc,
            'device': {'deviceName': 'migrated'},
          },
        },
      );
      final c = await repo.load();
      expect(c.device.deviceName, 'migrated');
      expect(jsonDecode(cfg().readAsStringSync())['schemaVersion'], 2);
      expect(File('${dir.path}/config.json.v1.bak').existsSync(), isTrue);
      expect(await repo.load(), c);
    });

    test('a missing migration step fails loudly and keeps the file', () async {
      cfg().writeAsStringSync('{"schemaVersion": 1}');
      final repo = JsonConfigRepository(
        dir,
        schemaVersion: 2,
        migrations: const {},
      );
      await expectLater(repo.load(), throwsStateError);
      expect(jsonDecode(cfg().readAsStringSync())['schemaVersion'], 1);
    });

    test('unknown keys are ignored on read', () async {
      cfg().writeAsStringSync(
        '{"schemaVersion": 1, "device": {"deviceName": "a", "x": 1}, "extra": []}',
      );
      expect((await JsonConfigRepository(dir).load()).device.deviceName, 'a');
    });
  });

  group('atomic write', () {
    test(
      'a failing rename leaves the old file intact and the repo usable',
      () async {
        final good = JsonConfigRepository(dir);
        await good.save(sample);
        final before = cfg().readAsStringSync();

        var fail = true;
        final repo = JsonConfigRepository(
          dir,
          renameFile: (from, to) async {
            if (fail) throw const FileSystemException('disk gone');
            await from.rename(to);
          },
        );
        await expectLater(
          repo.save(AppConfig.empty),
          throwsA(isA<FileSystemException>()),
        );
        expect(cfg().readAsStringSync(), before);
        expect(await good.load(), sample);

        fail = false;
        await repo.save(AppConfig.empty);
        expect(await good.load(), AppConfig.empty);
      },
    );

    test('a leftover tmp file from a crash is ignored', () async {
      File('${dir.path}/config.json.tmp').writeAsStringSync('{half');
      final repo = JsonConfigRepository(dir);
      expect(await repo.load(), AppConfig.empty);
      await repo.save(sample);
      expect(await repo.load(), sample);
      expect(jsonDecode(cfg().readAsStringSync()), isA<Map>());
    });

    test('a failed rename removes its temporary file', () async {
      final repo = JsonConfigRepository(
        dir,
        renameFile: (from, to) async => throw const FileSystemException('x'),
      );
      await expectLater(repo.save(sample), throwsA(isA<FileSystemException>()));
      expect(names(), isEmpty);
    });

    test(
      'two repositories (two processes) writing at once never corrupt the file',
      () async {
        final a = JsonConfigRepository(dir);
        final b = JsonConfigRepository(dir);
        AppConfig cfgOf(String n) => AppConfig(
          device: DeviceSettings(deviceName: n),
          games: [
            for (var i = 0; i < 200; i++)
              Game(
                id: '$n$i',
                label: n * 20,
                remoteId: 'r',
                targetFolder: '/t',
              ),
          ],
        );
        await Future.wait([
          for (var i = 0; i < 20; i++) ...[
            a.save(cfgOf('a')),
            b.save(i.isEven ? cfgOf('b') : AppConfig.empty),
          ],
        ]);
        final loaded = await JsonConfigRepository(dir).load();
        expect(names().where((n) => n.contains('corrupt')), isEmpty);
        expect(
          loaded.device.deviceName == null ||
              loaded.device.deviceName == 'a' ||
              loaded.device.deviceName == 'b',
          isTrue,
        );
        expect(names().where((n) => n.endsWith('.tmp')), isEmpty);
      },
    );
  });

  group('update', () {
    test('applies the change and returns the new config', () async {
      final repo = JsonConfigRepository(dir);
      final next = await repo.update(
        (c) => c.copyWith(device: const DeviceSettings(deviceName: 'a')),
      );
      expect(next.device.deviceName, 'a');
      expect((await repo.load()).device.deviceName, 'a');
    });

    test('concurrent updates do not lose changes', () async {
      final repo = JsonConfigRepository(dir);
      await Future.wait([
        for (var i = 0; i < 50; i++)
          repo.update(
            (c) => c.copyWith(
              games: [
                ...c.games,
                Game(
                  id: 'g$i',
                  label: 'G$i',
                  remoteId: 'r',
                  targetFolder: '/t$i',
                ),
              ],
            ),
          ),
      ]);
      final c = await JsonConfigRepository(dir).load();
      expect(c.games.map((g) => g.id).toSet(), {
        for (var i = 0; i < 50; i++) 'g$i',
      });
      expect(c.games.map((g) => g.id), [for (var i = 0; i < 50; i++) 'g$i']);
    });

    test(
      'a throwing change does not block later updates or write anything',
      () async {
        final repo = JsonConfigRepository(dir);
        await expectLater(
          repo.update((c) => throw StateError('no')),
          throwsStateError,
        );
        await repo.update((c) => sample);
        expect(await repo.load(), sample);
      },
    );
  });

  test('in-memory repository behaves the same for the basics', () async {
    final repo = InMemoryConfigRepository();
    expect(await repo.load(), AppConfig.empty);
    await repo.update((c) => sample);
    expect(await repo.load(), sample);
    await repo.save(AppConfig.empty);
    expect(await repo.load(), AppConfig.empty);
  });

  test(
    'config file content is valid JSON with the documented layout',
    () async {
      await JsonConfigRepository(dir).save(sample);
      final j = jsonDecode(cfg().readAsStringSync()) as Map<String, Object?>;
      expect(
        j.keys,
        containsAll(['schemaVersion', 'device', 'remotes', 'games']),
      );
    },
  );
}
