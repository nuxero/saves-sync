// Runs against a real `rclone serve webdav` over HTTPS (spec webdav-remote,
// design 10.4). Skipped unless WEBDAV_TEST_URL is set; when it is set and the
// server does not answer, the tests fail.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/awkward_names.dart';
import '../fakes/fake_secret_store.dart';
import '../fakes/remote_storage_contract.dart';

final String? _url = Platform.environment['WEBDAV_TEST_URL'];

HttpClient _client() => HttpClient(
  context: SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificates(
      Platform.environment['WEBDAV_TEST_CA'] ?? 'test/fixtures/webdav/ca.pem',
    ),
);

Future<WebDavStorage> _make(String? base) async {
  final FakeSecretStore secrets = FakeSecretStore();
  await secrets.writePassword(
    'r1',
    Platform.environment['WEBDAV_TEST_PASSWORD'] ?? '',
  );
  final EndpointValid e = parseWebDavEndpoint(_url!, base) as EndpointValid;
  return WebDavStorage(
    endpoint: e.endpoint,
    username: Platform.environment['WEBDAV_TEST_USER'] ?? 'test',
    remoteId: 'r1',
    secrets: secrets,
    clientFactory: _client,
  );
}

/// A storage with a fresh, empty base folder on the server.
Future<WebDavStorage> freshBase() async {
  final String name =
      't-${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 20)}';
  await (await _make(null)).createFolder(RelPath([name]));
  return _make(name);
}

void main() {
  if (_url == null) {
    test('rclone tests', () {}, skip: 'WEBDAV_TEST_URL is not set');
    return;
  }

  group('rclone serve webdav', () {
    remoteStorageContract(freshBase);

    test('testRemoteStorage passes and cleans up', () async {
      final WebDavStorage s = await freshBase();
      final ConnectionTestResult r = await testRemoteStorage(s);
      expect(r.ok, isTrue, reason: '${r.firstError}');
      expect(r.leftovers, isEmpty);
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('awkward names work at every level', () async {
      final WebDavStorage s = await freshBase();
      RelPath dir = RelPath.root;
      for (final String n in awkward) {
        dir = dir.child(n);
        await s.createFolder(dir);
        final RelPath f = dir.child('$n.sav');
        await s.upload(f, Stream<List<int>>.value(<int>[1, 2, 3]), length: 3);
        expect((await s.stat(f))!.size, 3, reason: n);
        expect((await s.list(dir)).single.name, '$n.sav', reason: n);
      }
      final RelPath top = RelPath([awkward.first]);
      await s.rename(top, RelPath(['renamed folder #1']));
      expect(await s.stat(top), isNull);
      await s.delete(RelPath(['renamed folder #1']));
    });

    test('a wrong password is a credentials error', () async {
      final FakeSecretStore secrets = FakeSecretStore();
      await secrets.writePassword('r1', 'definitely-wrong');
      final EndpointValid e = parseWebDavEndpoint(_url!, null) as EndpointValid;
      final WebDavStorage s = WebDavStorage(
        endpoint: e.endpoint,
        username: 'test',
        remoteId: 'r1',
        secrets: secrets,
        clientFactory: _client,
      );
      await expectLater(
        s.list(RelPath.root),
        throwsA(isA<StorageAuthFailed>()),
      );
    });
  });
}
