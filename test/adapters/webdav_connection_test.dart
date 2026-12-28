import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_services.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

void main() {
  late DavHarness h;
  late WebDavStorage s;
  setUp(() async {
    h = await DavHarness.start();
    s = h.make(base: 'b');
  });
  tearDown(() => h.close());

  group('testRemoteStorage on WebDAV', () {
    test('passes and leaves nothing behind', () async {
      final ConnectionTestResult r = await testRemoteStorage(s);
      expect(r.ok, isTrue, reason: '${r.firstError}');
      expect(r.leftovers, isEmpty);
      expect(await s.list(RelPath.root), isEmpty);
      expect(r.accessLost, isFalse);
    });

    test('a server that reports no sizes still passes', () async {
      h.server
        ..reportSize = false
        ..headReportsSize = false;
      expect((await testRemoteStorage(s)).ok, isTrue);
    });

    test('it renames a folder, the .partial- step of a push', () async {
      await testRemoteStorage(s);
      final List<RecordedRequest> moves = h.server.requestsOf('MOVE');
      expect(moves, hasLength(2));
      expect(moves.last.path, endsWith('/'));
      expect(moves.last.headers['overwrite'], 'F');
    });

    final List<
      (
        String name,
        void Function(FakeWebDavServer) setup,
        ConnectionStep step,
        Matcher error,
        bool leftovers,
      )
    >
    cases =
        <
          (
            String,
            void Function(FakeWebDavServer),
            ConnectionStep,
            Matcher,
            bool,
          )
        >[
          (
            'list: wrong password',
            (x) => x.forceStatus('PROPFIND', 401, times: 1),
            ConnectionStep.list,
            isA<StorageAuthFailed>(),
            false,
          ),
          (
            'list: not a WebDAV address',
            (x) => x.forceStatus('PROPFIND', 405, times: 1),
            ConnectionStep.list,
            isA<StorageOtherError>(),
            false,
          ),
          (
            'createFolder: read-only share',
            (x) => x.forceStatus('MKCOL', 403),
            ConnectionStep.createFolder,
            isA<StorageAuthFailed>(),
            false,
          ),
          (
            'writeFile: no space',
            (x) => x.forceStatus('PUT', 507),
            ConnectionStep.writeFile,
            isA<StorageOtherError>(),
            false,
          ),
          (
            'writeFile: wrong stored size',
            (x) => x.sizeLie = 2,
            ConnectionStep.writeFile,
            isA<StorageOtherError>(),
            false,
          ),
          (
            'renameFile: a proxy blocks MOVE',
            (x) => x.forceStatus('MOVE', 502, times: 1),
            ConnectionStep.renameFile,
            isA<StorageNetworkError>(),
            false,
          ),
          (
            'renameFolder: refused',
            (x) => x.forceStatus('MOVE', 403, skip: 1),
            ConnectionStep.renameFolder,
            isA<StorageAuthFailed>(),
            false,
          ),
          (
            'deleteFile: refused, and cleanup fails too',
            (x) => x.forceStatus('DELETE', 403),
            ConnectionStep.deleteFile,
            isA<StorageAuthFailed>(),
            true,
          ),
          (
            'deleteFolder: refused once, cleanup works',
            (x) => x.forceStatus('DELETE', 423, skip: 1, times: 1),
            ConnectionStep.deleteFolder,
            isA<StorageOtherError>(),
            false,
          ),
        ];

    for (final c in cases) {
      test(c.$1, () async {
        c.$2(h.server);
        final ConnectionTestResult r = await testRemoteStorage(s);
        expect(r.ok, isFalse);
        expect(r.firstFailure!.step, c.$3);
        expect(r.firstError, c.$4);
        expect(r.firstError!.message, isNotEmpty);
        expect(r.steps.last.step, c.$3, reason: 'later steps are skipped');
        expect(r.leftovers.isNotEmpty, c.$5);
        if (!c.$5) {
          h.server.clearFaults();
          expect(
            await s.list(RelPath.root),
            isEmpty,
            reason: 'the test cleaned up after itself',
          );
        }
        for (final String n in r.leftovers) {
          expect(n, startsWith(connectionTestPrefix));
          expect(SnapshotName.tryParse(n), isNull);
        }
      });
    }
  });

  group('createWebDavStorage', () {
    test('builds a working storage from the saved remote', () async {
      final FakeSecretStore secrets = FakeSecretStore();
      await secrets.writePassword('id-1', h.server.password);
      h.server.makeDir(<String>['Saves']);
      final WebDavStorage w = createWebDavStorage(
        WebDavRemote(
          id: 'id-1',
          name: 'Home',
          url: h.server.url,
          basePath: 'Saves',
          username: h.server.username,
        ),
        secrets: secrets,
        log: InMemoryOperationLog(),
        clientFactory: FakeWebDavServer.trustingClient,
      );
      expect((await testRemoteStorage(w)).ok, isTrue);
      expect(h.server.requests.first.path, startsWith('/dav/Saves/'));
    });

    // http:// is valid since webdav-tls; see webdav_plain_http_test.dart.
    for (final String url in <String>[
      'ftp://example.com',
      'https://u:p@example.com',
      'not a url',
      '',
    ]) {
      test('an invalid saved address "$url" gives a fixed message', () {
        expect(
          () => createWebDavStorage(
            WebDavRemote(id: 'x', name: 'n', url: url, username: 'u'),
            secrets: FakeSecretStore(),
          ),
          throwsA(
            isA<StorageOtherError>().having(
              (e) => e.message,
              'message',
              allOf(contains('not valid'), isNot(contains('p@'))),
            ),
          ),
        );
      });
    }

    test('a user name with a colon is refused', () {
      expect(
        () => createWebDavStorage(
          WebDavRemote(
            id: 'x',
            name: 'n',
            url: 'https://example.com',
            username: 'a:b',
          ),
          secrets: FakeSecretStore(),
        ),
        throwsA(isA<StorageOtherError>()),
      );
    });
  });
}
