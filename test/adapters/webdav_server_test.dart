// Runs against a real WebDAV server (spec webdav-compat, WC2, design 7).
//
// tool/webdav-servers/start.sh sets the variables for rclone, Apache, nginx
// and Nextcloud; docs/manual-tests/webdav-compat.md shows a manual run. The
// file is skipped when WEBDAV_TEST_URL is unset, and fails when it is set and
// the server does not answer. Expectations that differ by server come only
// from test/fakes/server_profiles.dart.
//
// PHP servers are slow per request (Nextcloud takes about 90 seconds for the
// whole file on a laptop), so each test gets five minutes.
@Timeout(Duration(minutes: 5))
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_errors.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/awkward_names.dart';
import '../fakes/cutting_proxy.dart';
import '../fakes/remote_storage_contract.dart';
import '../fakes/server_profiles.dart';
import '../fakes/webdav_test_server.dart';

const int mib = 1024 * 1024;

Stream<List<int>> bytes(List<int> b) => Stream<List<int>>.value(b);

Stream<List<int>> generated(int total) async* {
  final Uint8List chunk = Uint8List(64 * 1024);
  for (int i = 0; i < chunk.length; i++) {
    chunk[i] = i % 251;
  }
  int sent = 0;
  while (sent < total) {
    final int n = total - sent < chunk.length ? total - sent : chunk.length;
    sent += n;
    yield n == chunk.length ? chunk : Uint8List.sublistView(chunk, 0, n);
  }
}

void main() {
  final TestServer? server = TestServer.fromEnvironment();
  if (server == null) {
    test('server tests', () {}, skip: 'WEBDAV_TEST_URL is not set');
    return;
  }
  final ServerProfile profile = server.profile;

  group('${server.name}:', () {
    tearDownAll(server.cleanUp);

    remoteStorageContract(() => server.fresh());

    test('testRemoteStorage passes and cleans up', () async {
      final WebDavStorage s = await server.fresh();
      final ConnectionTestResult r = await testRemoteStorage(s);
      if (profile.hidesDotNames) {
        expect(r.firstFailure?.step, ConnectionStep.listShowsNew);
      } else {
        expect(r.ok, isTrue, reason: '${r.firstError}');
      }
      expect(r.leftovers, isEmpty);
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('awkward names work at every level', () async {
      final WebDavStorage s = await server.fresh();
      final List<String> names = <String>[...awkward, 'cafe\u0301'];
      RelPath dir = RelPath.root;
      for (final String n in names) {
        dir = dir.child(n);
        await s.createFolder(dir);
        final RelPath f = dir.child('$n.sav');
        await s.upload(f, bytes(<int>[1, 2, 3]), length: 3);
        expect((await s.stat(f))!.size, 3, reason: n);
        final String? listed = profile.listedName('$n.sav');
        expect(
          (await s.list(dir)).map((RemoteEntry e) => e.name),
          listed == null ? isEmpty : <String>[listed],
          reason: n,
        );
      }
      final RelPath top = RelPath([names.first]);
      await s.rename(top, RelPath(['renamed folder #1']));
      expect(await s.stat(top), isNull);
      await s.delete(RelPath(['renamed folder #1']));
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('the remote layout: partial snapshot, rename, list, delete', () async {
      final WebDavStorage s = await server.fresh();
      const String name = '2025-01-15_08-00-00_laptop';
      final RelPath partial = RelPath(['game', '.partial-$name']);
      await s.createFolder(RelPath(['game']));
      await s.createFolder(partial);
      await s.createFolder(partial.child('sub'));
      await s.upload(partial.child('a.sav'), bytes(<int>[1, 2]), length: 2);
      await s.upload(
        partial.child('sub').child('b.sav'),
        bytes(<int>[3, 4, 5]),
        length: 3,
      );
      expect(
        (await s.list(RelPath(['game']))).map((RemoteEntry e) => e.name),
        profile.hidesDotNames ? isEmpty : <String>['.partial-$name'],
      );
      await s.rename(partial, RelPath(['game', name]));
      final List<RemoteEntry> game = await s.list(RelPath(['game']));
      expect(game.map((RemoteEntry e) => e.name), <String>[name]);
      final List<RemoteEntry> snap = await s.list(RelPath(['game', name]));
      expect(
        <String, int?>{for (final RemoteEntry e in snap) e.name: e.size},
        <String, int?>{'a.sav': 2, 'sub': null},
      );
      expect((await s.stat(RelPath(['game', name, 'sub', 'b.sav'])))!.size, 3);
      await s.createFolder(RelPath(['.save-sync-test-0a1b2c3d']));
      await s.delete(RelPath(['.save-sync-test-0a1b2c3d']));
      await s.delete(RelPath(['game', name]));
      expect(await s.list(RelPath(['game'])), isEmpty);
    });

    test('rename never replaces an existing file or folder (D3)', () async {
      final WebDavStorage s = await server.fresh();
      await s.upload(RelPath(['a.sav']), bytes(<int>[1]), length: 1);
      await s.upload(RelPath(['b.sav']), bytes(<int>[2, 2]), length: 2);
      await expectLater(
        s.rename(RelPath(['a.sav']), RelPath(['b.sav'])),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect((await s.stat(RelPath(['b.sav'])))!.size, 2);
      await s.createFolder(RelPath(['x']));
      await s.createFolder(RelPath(['y']));
      await expectLater(
        s.rename(RelPath(['x']), RelPath(['y'])),
        throwsA(isA<StorageAlreadyExists>()),
      );
      expect(await s.stat(RelPath(['x'])), isNotNull);
    });

    test('an upload into a missing folder is "not found" (F1)', () async {
      final WebDavStorage s = await server.fresh();
      await expectLater(
        s.upload(RelPath(['nope', 'x.sav']), bytes(<int>[1]), length: 1),
        throwsA(isA<StorageNotFound>()),
      );
    });

    test('a name the server refuses gets the name message (F2)', () async {
      final WebDavStorage s = await server.fresh();
      final RelPath f = RelPath(['save.part']);
      if (profile.refuses('save.part')) {
        await expectLater(
          s.upload(f, bytes(<int>[1]), length: 1),
          throwsA(
            isA<StorageOtherError>().having(
              (StorageOtherError e) => e.message,
              'message',
              nameRefusedMessage,
            ),
          ),
        );
      } else {
        await s.upload(f, bytes(<int>[1]), length: 1);
        expect((await s.stat(f))!.size, 1);
      }
    });

    group('dropped connections (WC4)', () {
      late CuttingProxy proxy;
      setUp(() async {
        final Uri u = Uri.parse(server.url);
        proxy = await CuttingProxy.start(u.host, u.port);
      });
      tearDown(() => proxy.close());

      const DavLimits limits = DavLimits(
        putReply: Duration(seconds: 30),
        downloadStall: Duration(seconds: 30),
      );
      const int size = 32 * mib;

      test('a PUT cut in the middle, then repaired', () async {
        final String base = await server.freshFolder();
        final WebDavStorage cut = await server.storage(
          base: base,
          viaProxy: proxy.port,
          limits: limits,
        );
        final WebDavStorage direct = await server.storage(base: base);
        final RelPath f = RelPath(['big.bin']);
        proxy.cutUpstreamAfter(size ~/ 2);
        final Stopwatch w = Stopwatch()..start();
        await expectLater(
          cut.upload(f, generated(size), length: size),
          throwsA(isA<StorageNetworkError>()),
        );
        expect(w.elapsed, lessThan(const Duration(seconds: 60)));
        expect(proxy.cuts, 1);
        // For the table (WC4.4), not asserted.
        final RemoteEntry? left = await direct.stat(f);
        // ignore: avoid_print
        print(
          '${server.name}: after a cut PUT the server '
          '${left == null ? 'kept no file' : 'kept ${left.size} bytes'}',
        );
        await direct.upload(f, generated(size), length: size);
        expect((await direct.stat(f))!.size, size);
      });

      test('a GET cut in the middle never looks complete', () async {
        final String base = await server.freshFolder();
        final WebDavStorage direct = await server.storage(base: base);
        final RelPath f = RelPath(['big.bin']);
        await direct.upload(f, generated(size), length: size);
        final WebDavStorage cut = await server.storage(
          base: base,
          viaProxy: proxy.port,
          limits: limits,
        );
        proxy.cutDownstreamAfter(size ~/ 2);
        int got = 0;
        await expectLater(() async {
          await for (final List<int> c in cut.download(f)) {
            got += c.length;
          }
        }(), throwsA(isA<StorageNetworkError>()));
        // The body started, and the armed cut ended it.
        expect(got, greaterThan(0));
        expect(got, lessThan(size));
        expect(proxy.cuts, 1);
      });
    });

    test(
      'the legacy address works too (WC3.8)',
      () async {
        expect(
          server.legacyUrl,
          isNotNull,
          reason: 'WEBDAV_TEST_LEGACY_URL is required for ${server.name}',
        );
        final String base = await server.freshFolder();
        final WebDavStorage s = await server.storage(
          url: server.legacyUrl,
          base: base,
        );
        await s.createFolder(RelPath(['d']));
        await s.upload(RelPath(['d', 'f.sav']), bytes(<int>[7]), length: 1);
        expect((await s.list(RelPath(['d']))).single.size, 1);
        await s.delete(RelPath(['d']));
      },
      // A server whose profile has a legacy address must test it (WC3.8).
      skip: server.legacyUrl == null && !profile.hasLegacyUrl
          ? 'WEBDAV_TEST_LEGACY_URL is not set'
          : false,
    );

    // Last, so a server that slows down after failed logins does not slow
    // the other tests (WC2.5).
    test('a wrong password is a credentials error', () async {
      final WebDavStorage s = await server.storage(
        password: 'definitely-wrong',
      );
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageAuthFailed>().having(
            (StorageAuthFailed e) => e.reason,
            'reason',
            AuthFailedReason.credentials,
          ),
        ),
      );
    });
  });
}
