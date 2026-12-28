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

import '../../tool/webdav_capture.dart'
    show captureFiles, captureFolder, redactWith;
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

  group('redaction (WC7.2)', () {
    final Uri root = Uri.parse(
      'https://nas.local:5006/remote.php/dav/files/alice/saves-%C3%A9%20(1)/',
    );
    String r(String t) => redactWith(t, root: root, cap: 'cap-1f');

    test('the root path in any percent-encoding', () {
      for (final String path in <String>[
        '/remote.php/dav/files/alice/saves-%C3%A9%20(1)',
        '/remote.php/dav/files/alice/saves-%c3%a9%20%281%29',
        '/remote.php/dav/files/alice/saves-%c3%a9%20(1)',
        '/remote%2Ephp/dav/files/%61lice/saves-%C3%A9%20(1)',
      ]) {
        final String out = r('<d:href>$path/cap-1f/x.sav</d:href>');
        expect(out, '<d:href>{root}/{cap}/x.sav</d:href>', reason: path);
        expect(out.contains('alice'), isFalse);
      }
    });

    test('a Location with the origin, and nothing else', () {
      expect(
        r(
          'https://nas.local:5006/remote.php/dav/files/alice/saves-%c3%a9%20(1)/cap-1f/d/',
        ),
        '{origin}{root}/{cap}/d/',
      );
      // Names are case-sensitive: another case is another path.
      expect(
        r('<d:href>/remote.php/dav/files/Alice/saves-%C3%A9%20(1)/</d:href>'),
        contains('Alice'),
      );
      // A namespace that merely contains the path is left alone.
      expect(
        redactWith(
          'xmlns:lp2="http://apache.org/dav/props/"',
          root: Uri.parse('https://h/dav/'),
          cap: 'cap-2e',
        ),
        'xmlns:lp2="http://apache.org/dav/props/"',
      );
    });
  });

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
        // On a fresh capture in CI the password of the run is known.
        final String pw = Platform.environment['WEBDAV_TEST_PASSWORD'] ?? '';
        for (final File f in d.listSync().whereType<File>()) {
          final String t = f.readAsStringSync();
          if (pw.isNotEmpty) {
            // The value itself must not be in the reason.
            expect(t.contains(pw), isFalse, reason: 'password in ${f.path}');
          }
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

        // The folder without its slash: a 207 must parse, a redirect has
        // no body to save.
        final Map<String, Object?> cases =
            (jsonDecode(File('${d.path}/summary.json').readAsStringSync())
                    as Map<String, Object?>)['cases']!
                as Map<String, Object?>;
        final int noslash =
            (cases['stat-folder-noslash']! as Map<String, Object?>)['status']!
                as int;
        final File noslashXml = File('${d.path}/stat-folder-noslash.xml');
        if (noslash == 207) {
          expect(noslashXml.existsSync(), isTrue);
          h.server.propfindBody = load('stat-folder-noslash.xml');
          final RemoteEntry? e = await s.stat(RelPath([captureFolder]));
          expect(e?.type, EntryType.directory);
        } else {
          expect(noslash, inInclusiveRange(300, 399));
          expect(noslashXml.existsSync(), isFalse);
        }

        h.server.putFile(<String>['cap', 'cafe\u0301.sav'], <int>[1, 2, 3, 4]);
        h.server.propfindBody = load('stat-nfd-file.xml');
        final RemoteEntry? nfd = await s.stat(RelPath(['cafe\u0301.sav']));
        expect(nfd?.size, 4);
      });
    });
  }
}
