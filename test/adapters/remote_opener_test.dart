import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/platform/remote_opener.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

class _CountingSecrets extends FakeSecretStore {
  int reads = 0;
  @override
  Future<String?> readPassword(String remoteId) {
    reads++;
    return super.readPassword(remoteId);
  }
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('opener_test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  AppRemoteOpener opener({_CountingSecrets? secrets, bool trusting = false}) =>
      AppRemoteOpener(
        folders: LocalFolderAccess(),
        secrets: secrets ?? _CountingSecrets(),
        log: InMemoryOperationLog(),
        clientFactory: trusting ? FakeWebDavServer.trustingClient : null,
      );

  test('a storage folder model gives a working storage', () async {
    File(p.join(tmp.path, 'a.txt')).writeAsStringSync('hi');
    Directory(p.join(tmp.path, 'sub')).createSync();
    final RemoteHandle h = opener().open(
      StorageFolderRemote(id: 'r1', name: 'n', folder: tmp.path),
    );
    final List<RemoteEntry> entries = await h.storage.list(RelPath.root);
    expect(entries.map((RemoteEntry e) => e.name).toSet(), <String>{
      'a.txt',
      'sub',
    });
    h.close();
  });

  test(
    'a storage folder on a missing folder fails on use, not on open',
    () async {
      final RemoteHandle h = opener().open(
        StorageFolderRemote(
          id: 'r1',
          name: 'n',
          folder: p.join(tmp.path, 'missing'),
        ),
      );
      await expectLater(
        h.storage.list(RelPath.root),
        throwsA(isA<StorageAccessLost>()),
      );
    },
  );

  group('WebDAV', () {
    late DavHarness dav;
    setUp(() async {
      dav = await DavHarness.start();
      dav.server.makeDir(<String>['base']);
    });
    tearDown(() => dav.close());

    WebDavRemote remote([String base = 'base']) => WebDavRemote(
      id: 'r1',
      name: 'n',
      url: dav.server.url,
      basePath: base,
      username: dav.server.username,
    );

    test('a WebDAV model gives a storage that talks to the server', () async {
      dav.server.putFile(<String>['base', 'f.txt'], <int>[1, 2, 3]);
      final RemoteHandle h = AppRemoteOpener(
        folders: LocalFolderAccess(),
        secrets: dav.secrets,
        log: InMemoryOperationLog(),
        clientFactory: FakeWebDavServer.trustingClient,
      ).open(remote());
      final List<RemoteEntry> entries = await h.storage.list(RelPath.root);
      expect(entries.single.name, 'f.txt');
      expect(entries.single.size, 3);
      h.close();
    });

    test('open sends no request and does not read the password', () {
      final _CountingSecrets secrets = _CountingSecrets();
      final RemoteHandle h = opener(
        secrets: secrets,
        trusting: true,
      ).open(remote());
      expect(dav.server.requests, isEmpty);
      expect(secrets.reads, 0);
      h.close();
    });

    test('the password is read when the first request needs it', () async {
      final _CountingSecrets secrets = _CountingSecrets();
      await secrets.writePassword('r1', dav.server.password);
      final RemoteHandle h = opener(
        secrets: secrets,
        trusting: true,
      ).open(remote());
      await h.storage.list(RelPath.root);
      expect(secrets.reads, greaterThan(0));
      h.close();
    });

    test('an address that no longer parses throws StorageOtherError', () {
      final WebDavRemote bad = WebDavRemote(
        id: 'r1',
        name: 'n',
        url: 'not a url',
        username: 'u',
      );
      expect(() => opener().open(bad), throwsA(isA<StorageOtherError>()));
    });

    test('close twice is safe', () {
      final RemoteHandle h = opener(trusting: true).open(remote());
      h.close();
      h.close();
    });

    test('an http:// remote without a confirmation needs trust', () async {
      final WebDavRemote http = WebDavRemote(
        id: 'r1',
        name: 'n',
        url: 'http://127.0.0.1:1/dav',
        username: 'u',
      );
      final RemoteHandle h = opener().open(http);
      await expectLater(
        h.storage.list(RelPath.root),
        throwsA(isA<StorageTrustRequired>()),
      );
      h.close();
    });
  });

  test('the model type decides: both models are handled', () {
    final RemoteOpener o = opener();
    expect(
      o.open(StorageFolderRemote(id: 'a', name: 'n', folder: tmp.path)),
      isA<RemoteHandle>(),
    );
  });
}
