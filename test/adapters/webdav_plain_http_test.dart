// Spec webdav-tls: http:// remotes, with and without the user's confirmation
// (design 9.3).
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_services.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/remote_storage_contract.dart';
import '../fakes/webdav_harness.dart';

class _CountingStore extends FakeSecretStore {
  int reads = 0;
  @override
  Future<String?> readPassword(String remoteId) {
    reads++;
    return super.readPassword(remoteId);
  }
}

final Matcher notConfirmed = isA<StorageTrustRequired>()
    .having((e) => e.problem, 'problem', TrustProblem.plainHttpNotConfirmed)
    .having((e) => e.presented, 'presented', isNull)
    .having((e) => e.message, 'message', contains('unencrypted'));

/// Runs every operation of [s] and returns what each threw.
Future<List<Object?>> everyOperation(WebDavStorage s) async {
  final RelPath f = RelPath(['f']);
  final List<Future<Object?> Function()> ops = <Future<Object?> Function()>[
    () => s.list(RelPath.root),
    () => s.stat(f),
    () => s.createFolder(RelPath(['d'])),
    () => s.upload(f, Stream<List<int>>.value(<int>[1, 2, 3]), length: 3),
    () => s.download(f).drain<void>(),
    () => s.rename(f, RelPath(['g'])),
    () => s.delete(f),
  ];
  final List<Object?> out = <Object?>[];
  for (final Future<Object?> Function() op in ops) {
    try {
      await op();
      out.add(null);
    } catch (e) {
      out.add(e);
    }
  }
  return out;
}

void main() {
  group('without a confirmation nothing is sent', () {
    late ServerSocket socket;
    int accepted = 0;
    setUp(() async {
      accepted = 0;
      socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      socket.listen((Socket c) {
        accepted++;
        c.destroy();
      });
    });
    tearDown(() => socket.close());

    String url() => 'http://127.0.0.1:${socket.port}/dav';

    test('a storage built directly: every operation refuses, no connection, '
        'no password read', () async {
      final _CountingStore secrets = _CountingStore();
      await secrets.writePassword('r1', 'pw');
      final WebDavStorage s = WebDavStorage(
        endpoint: (parseWebDavEndpoint(url(), null) as EndpointValid).endpoint,
        username: 'u',
        remoteId: 'r1',
        secrets: secrets,
      );
      expect(await everyOperation(s), everyElement(notConfirmed));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(accepted, 0);
      expect(secrets.reads, 0);
    });

    test('createWebDavStorage without a confirmation', () async {
      final WebDavStorage s = createWebDavStorage(
        WebDavRemote(id: 'r1', name: 'n', url: url(), username: 'u'),
        secrets: FakeSecretStore(),
      );
      expect(await everyOperation(s), everyElement(notConfirmed));
      expect(accepted, 0);
    });

    test('a confirmation for another origin does not count', () async {
      final WebDavStorage s = createWebDavStorage(
        WebDavRemote(
          id: 'r1',
          name: 'n',
          url: url(),
          username: 'u',
          plainHttpConfirmedFor: 'http://127.0.0.1:${socket.port + 1}',
        ),
        secrets: FakeSecretStore(),
      );
      await expectLater(s.list(RelPath.root), throwsA(notConfirmed));
      expect(accepted, 0);
    });

    test('DavHttp refuses an http:// URL with system trust before it '
        'connects', () async {
      final DavHttp http = DavHttp(
        endpoint: (parseWebDavEndpoint(url(), null) as EndpointValid).endpoint,
        username: 'u',
        readPassword: () async => 'pw',
      );
      addTearDown(http.close);
      await expectLater(
        http.send('PROPFIND', Uri.parse('${url()}/')),
        throwsA(notConfirmed),
      );
      final DavHttp pinned = DavHttp(
        endpoint: (parseWebDavEndpoint(url(), null) as EndpointValid).endpoint,
        username: 'u',
        readPassword: () async => 'pw',
        trust: DavTrust.pinned(
          CertificatePin(
            origin: 'https://127.0.0.1:${socket.port}',
            sha256: 'ab' * 32,
            subject: 's',
            issuer: 'i',
            notAfter: DateTime.utc(2046),
          ),
        ),
      );
      addTearDown(pinned.close);
      await expectLater(
        pinned.send('GET', Uri.parse('${url()}/x')),
        throwsA(notConfirmed),
      );
      expect(accepted, 0);
    });

    test('a plain HTTP trust for another origin is refused before it '
        'connects (review)', () async {
      final WebDavEndpoint e =
          (parseWebDavEndpoint(url(), null) as EndpointValid).endpoint;
      final DavHttp http = DavHttp(
        endpoint: e,
        username: 'u',
        readPassword: () async => 'pw',
        trust: DavTrust.plainHttp('http://127.0.0.1:${socket.port + 1}'),
      );
      addTearDown(http.close);
      await expectLater(
        http.send('PROPFIND', Uri.parse('${url()}/')),
        throwsA(notConfirmed),
      );
      final _CountingStore secrets = _CountingStore();
      await secrets.writePassword('r1', 'pw');
      final WebDavStorage s = WebDavStorage(
        endpoint: e,
        username: 'u',
        remoteId: 'r1',
        secrets: secrets,
        trust: const DavTrust.plainHttp('http://other.example:80'),
      );
      expect(await everyOperation(s), everyElement(notConfirmed));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(accepted, 0);
      expect(secrets.reads, 0);
    });

    test('a plain HTTP trust for the same origin is accepted', () {
      final WebDavEndpoint e =
          (parseWebDavEndpoint(url(), null) as EndpointValid).endpoint;
      final DavTrust t = DavTrust.forRemote(
        WebDavRemote(
          id: 'r',
          name: 'n',
          url: url(),
          username: 'u',
        ).confirmPlainHttp(),
        e,
      );
      expect(t, isA<PlainHttpTrust>());
      expect((t as PlainHttpTrust).origin, e.origin);
    });

    test('the refusal is logged with the trust problem', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      final WebDavStorage s = createWebDavStorage(
        WebDavRemote(id: 'r1', name: 'n', url: url(), username: 'u'),
        secrets: FakeSecretStore(),
        log: log,
      );
      await expectLater(s.stat(RelPath(['x'])), throwsA(notConfirmed));
      final List<LogEntry> e = await log.read();
      expect(e.single.fields['trust'], 'plainHttpNotConfirmed');
      expect(e.single.fields['error'], 'StorageTrustRequired');
    });
  });

  group('confirmed http://', () {
    late DavHarness h;
    setUpAll(() async => h = await DavHarness.start(plainHttp: true));
    tearDownAll(() => h.close());

    group('contract', () {
      remoteStorageContract(() => h.make());
    });

    test('testRemoteStorage through createWebDavStorage', () async {
      h.server.makeDir(<String>['ct']);
      final WebDavRemote r = WebDavRemote(
        id: 'r1',
        name: 'Old NAS',
        url: h.server.url,
        basePath: 'ct',
        username: h.server.username,
      ).confirmPlainHttp();
      expect(r.plainHttpConfirmed, isTrue);
      final ConnectionTestResult res = await testRemoteStorage(
        createWebDavStorage(r, secrets: h.secrets),
      );
      expect(res.ok, isTrue, reason: '${res.firstError}');
    });

    test('the server accepts the same credentials over http://', () async {
      final WebDavStorage s = h.make(base: 'auth');
      await s.list(RelPath.root);
      expect(h.server.requests.last.method, 'PROPFIND');
      expect(h.server.url, startsWith('http://'));
    });

    test('a pin on an http:// remote is ignored', () async {
      h.server.makeDir(<String>['pin']);
      final WebDavRemote r = WebDavRemote(
        id: 'r1',
        name: 'n',
        url: h.server.url,
        basePath: 'pin',
        username: h.server.username,
        trustedCertificate: CertificatePin(
          origin: h.server.url.replaceFirst('http://', 'https://'),
          sha256: 'ab' * 32,
          subject: 's',
          issuer: 'i',
          notAfter: DateTime.utc(2046),
        ),
      ).confirmPlainHttp();
      expect(
        await createWebDavStorage(r, secrets: h.secrets).list(RelPath.root),
        isEmpty,
      );
    });

    test('a redirect to https:// asks for an https:// address and is not '
        'followed', () async {
      final WebDavStorage s = h.make(base: 'up');
      final String https =
          'https://127.0.0.1:${h.server.port}${h.server.prefix}/up/';
      h.server.redirect('PROPFIND', '${h.server.prefix}/up/', https, 301);
      addTearDown(h.server.clearFaults);
      final int before = h.server.requestsOf('PROPFIND').length;
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            allOf(contains('https://'), isNot(contains('127.0.0.1'))),
          ),
        ),
      );
      expect(h.server.requestsOf('PROPFIND'), hasLength(before + 1));
    });

    test('a redirect to another host is still "moved"', () async {
      final WebDavStorage s = h.make(base: 'mv');
      h.server.redirect(
        'PROPFIND',
        '${h.server.prefix}/mv/',
        'https://elsewhere.example/dav/mv/',
        302,
      );
      addTearDown(h.server.clearFaults);
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('moved'),
          ),
        ),
      );
    });
  });
}
