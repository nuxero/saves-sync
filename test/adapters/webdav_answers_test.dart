// Parses what real servers answered (spec webdav-compat, WC7.3, design 6.3).
//
// The captures in test/fixtures/webdav/answers/<server>/ come from
// tool/webdav_capture.dart. Each one is served back by the fake server, so
// the real `list` and `stat` code reads it, with the placeholders replaced by
// the fake server's origin, prefix and folder. CI also runs this file on a
// fresh capture (WEBDAV_ANSWERS_DIR) to find a server whose answers changed.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../../tool/webdav_capture.dart' show captureFiles, captureFolder;
import '../fakes/server_profiles.dart';
import '../fakes/webdav_harness.dart';

final String answersDir =
    Platform.environment['WEBDAV_ANSWERS_DIR'] ??
    'test/fixtures/webdav/answers';

void main() {
  final Directory dir = Directory(answersDir);
  final List<Directory> servers =
      dir.existsSync()
            ? dir.listSync().whereType<Directory>().toList()
            : <Directory>[]
        ..sort((Directory a, Directory b) => a.path.compareTo(b.path));

  test('there are captures', () {
    expect(servers, isNotEmpty, reason: 'no folders in $answersDir');
  });

  for (final Directory d in servers) {
    final String server = d.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    final ServerProfile profile = profileOf(server);
    // A server whose address has no path (rclone at `/`) has no {root}.
    final String prefix =
        File('${d.path}/list.xml').readAsStringSync().contains('{root}')
        ? '/dav'
        : '';

    group(server, () {
      late DavHarness h;
      setUp(() async => h = await DavHarness.start(prefix: prefix));
      tearDown(() => h.close());

      String load(String name) =>
          File('${d.path}/$name')
              .readAsStringSync()
              .replaceAll('{origin}', 'https://127.0.0.1:${h.server.port}')
              .replaceAll('{root}', h.server.prefix)
              .replaceAll('{cap}', 'cap');

      test('holds no secret, host or port (WC7.2)', () {
        for (final File f in d.listSync().whereType<File>()) {
          final String t = f.readAsStringSync();
          for (final String bad in <String>[
            'Authorization',
            'authorization',
            'Basic ',
            '127.0.0.1',
            'localhost',
            ':8443',
            ':8444',
            ':8445',
            ':8446',
          ]) {
            expect(t.contains(bad), isFalse, reason: '$bad in ${f.path}');
          }
        }
      });

      test('the summary has the status of every case', () {
        final Map<String, Object?> s = jsonDecode(
          File('${d.path}/summary.json').readAsStringSync(),
        ) as Map<String, Object?>;
        final Map<String, Object?> cases = s['cases']! as Map<String, Object?>;
        for (final String c in <String>[
          'list',
          'stat-file',
          'stat-missing',
          'mkcol-exists',
          'move-exists-file',
          'delete-folder-noslash',
          'put-noparent',
        ]) {
          expect(cases, contains(c));
        }
        // Overwrite: F was honored, so D3 is a second line of defense here.
        final Map<String, Object?> mf =
            cases['move-exists-file']! as Map<String, Object?>;
        expect(mf['targetSizeAfter'], mf['targetSizeBefore']);
      });

      test(
        'list reads every stored entry with the right type and size',
        () async {
          h.server.propfindBody = load('list.xml');
          final WebDavStorage s = h.make(base: 'cap');
          final List<RemoteEntry> got = await s.list(RelPath.root);
          final Map<String, RemoteEntry> byName = <String, RemoteEntry>{
            for (final RemoteEntry e in got) e.name: e,
          };
          final Map<String, int> expected = <String, int>{
            for (final MapEntry<String, int> f in captureFiles.entries)
              if (!profile.refuses(f.key) && profile.listedName(f.key) != null)
                profile.listedName(f.key)!: f.value,
          };
          expect(byName.keys.toSet(), <String>{
            ...expected.keys,
            captureFolder,
          }, reason: server);
          for (final MapEntry<String, int> f in expected.entries) {
            expect(byName[f.key]!.type, EntryType.file, reason: f.key);
            expect(byName[f.key]!.size, f.value, reason: f.key);
            expect(byName[f.key]!.modified, isNotNull, reason: f.key);
          }
          expect(byName[captureFolder]!.type, EntryType.directory);
          expect(byName[captureFolder]!.size, isNull);
        },
      );

      test('stat reads a file, a folder and an NFD name', () async {
        final WebDavStorage s = h.make(base: 'cap');
        h.server.putFile(<String>['cap', 'file.sav'], <int>[1, 2, 3, 4, 5]);
        h.server.propfindBody = load('stat-file.xml');
        final RemoteEntry? f = await s.stat(RelPath(['file.sav']));
        expect(f?.type, EntryType.file);
        expect(f?.size, 5);

        h.server.makeDir(<String>['cap', captureFolder]);
        h.server.propfindBody = load('stat-folder-slash.xml');
        final RemoteEntry? folder = await s.stat(RelPath([captureFolder]));
        expect(folder?.type, EntryType.directory);

        h.server.putFile(<String>['cap', 'cafe\u0301.sav'], <int>[1, 2, 3, 4]);
        h.server.propfindBody = load('stat-nfd-file.xml');
        final RemoteEntry? nfd = await s.stat(RelPath(['cafe\u0301.sav']));
        expect(nfd?.size, 4);
      });
    });
  }
}
