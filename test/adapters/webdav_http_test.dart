import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_errors.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/secret_exception.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

class _CountingStore extends FakeSecretStore {
  int reads = 0;
  @override
  Future<String?> readPassword(String remoteId) {
    reads++;
    return super.readPassword(remoteId);
  }
}

class _ThrowingStore extends FakeSecretStore {
  @override
  Future<String?> readPassword(String remoteId) async =>
      throw const SecretStoreLocked();
}

class _LockableStore extends FakeSecretStore {
  bool locked = true;
  int reads = 0;
  @override
  Future<String?> readPassword(String remoteId) async {
    reads++;
    if (locked) throw const SecretStoreLocked();
    return super.readPassword(remoteId);
  }
}

const DavLimits _fast = DavLimits(
  connect: Duration(milliseconds: 400),
  headers: Duration(milliseconds: 400),
  putReply: Duration(milliseconds: 400),
  downloadStall: Duration(milliseconds: 400),
  cleanup: Duration(milliseconds: 400),
);

Stream<List<int>> _bytes(List<int> b) => Stream<List<int>>.value(b);

void main() {
  group('authentication', () {
    late DavHarness h;
    setUp(() async => h = await DavHarness.start());
    tearDown(() => h.close());

    test(
      'every request carries valid Basic auth, UTF-8, from the first byte',
      () async {
        // The password holds ":" and a non-ASCII letter on purpose.
        final WebDavStorage s = h.make(base: 'b');
        await s.createFolder(RelPath(['g']));
        await s.upload(RelPath(['g', 'f']), _bytes(<int>[1]), length: 1);
        await s.list(RelPath(['g']));
        await s.rename(RelPath(['g']), RelPath(['g2']));
        await s.delete(RelPath(['g2']));
        expect(h.server.requests, isNotEmpty);
        expect(h.server.requests.every((r) => r.hadValidAuth), isTrue);
        // No request was answered 401 first: nothing waited for a challenge.
        expect(h.server.requests.every((r) => r.statusSent != 401), isTrue);
      },
    );

    test('the password is read once for many calls', () async {
      final _CountingStore store = _CountingStore();
      await store.writePassword('r1', h.server.password);
      final EndpointValid e =
          parseWebDavEndpoint(h.server.url, 'b') as EndpointValid;
      h.server.makeDir(<String>['b']);
      final WebDavStorage s = WebDavStorage(
        endpoint: e.endpoint,
        username: h.server.username,
        remoteId: 'r1',
        secrets: store,
        clientFactory: FakeWebDavServer.trustingClient,
      );
      for (int i = 0; i < 5; i++) {
        await s.list(RelPath.root);
      }
      expect(store.reads, 1);
    });

    test(
      'a 401 clears the cached password so a fixed one is read next',
      () async {
        await h.secrets.writePassword('r1', 'wrong');
        final WebDavStorage s = h.make(base: 'b');
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            isA<StorageAuthFailed>()
                .having((e) => e.reason, 'reason', AuthFailedReason.credentials)
                .having(
                  (e) => e.message,
                  'message',
                  contains('user name or password'),
                ),
          ),
        );
        await h.secrets.writePassword('r1', h.server.password);
        expect(await s.list(RelPath.root), isEmpty);
      },
    );

    test('a wrong user name is a credentials error', () async {
      final WebDavStorage s = h.make(base: 'b', username: 'mallory');
      await expectLater(
        s.list(RelPath.root),
        throwsA(isA<StorageAuthFailed>()),
      );
    });

    test(
      'no saved password: passwordUnavailable and nothing is sent',
      () async {
        await h.secrets.deletePassword('r1');
        final WebDavStorage s = h.make(base: 'b');
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            isA<StorageAuthFailed>().having(
              (e) => e.reason,
              'reason',
              AuthFailedReason.passwordUnavailable,
            ),
          ),
        );
        expect(h.server.requests, isEmpty);
      },
    );

    test(
      'a locked keyring is passwordUnavailable with its own message',
      () async {
        final EndpointValid e =
            parseWebDavEndpoint(h.server.url, 'b') as EndpointValid;
        final WebDavStorage s = WebDavStorage(
          endpoint: e.endpoint,
          username: 'alice',
          remoteId: 'r1',
          secrets: _ThrowingStore(),
          clientFactory: FakeWebDavServer.trustingClient,
        );
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            isA<StorageAuthFailed>()
                .having(
                  (e) => e.reason,
                  'reason',
                  AuthFailedReason.passwordUnavailable,
                )
                .having((e) => e.message, 'message', contains('locked')),
          ),
        );
        expect(h.server.requests, isEmpty);
      },
    );

    test(
      'after a locked keyring is unlocked, the same storage works',
      () async {
        final _LockableStore store = _LockableStore();
        await store.writePassword('r1', h.server.password);
        h.server.makeDir(<String>['b']);
        final EndpointValid e =
            parseWebDavEndpoint(h.server.url, 'b') as EndpointValid;
        final WebDavStorage s = WebDavStorage(
          endpoint: e.endpoint,
          username: h.server.username,
          remoteId: 'r1',
          secrets: store,
          clientFactory: FakeWebDavServer.trustingClient,
        );
        await expectLater(
          s.list(RelPath.root),
          throwsA(isA<StorageAuthFailed>()),
        );
        store.locked = false;
        expect(await s.list(RelPath.root), isEmpty);
        expect(store.reads, 2);
      },
    );

    test(
      'a 401 inside a 207 is forbidden: the password was accepted',
      () async {
        // A 207 is only sent for a request whose credentials were accepted,
        // so the cached password is right and is kept.
        final WebDavStorage s = h.make(base: 'b');
        h.server.putFile(['b', 'x'], <int>[1]);
        h.server.propfindBody =
            '<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">'
            '<D:response><D:href>/dav/b/x</D:href>'
            '<D:status>HTTP/1.1 401 Unauthorized</D:status></D:response>'
            '</D:multistatus>';
        await expectLater(
          s.stat(RelPath(['x'])),
          throwsA(
            isA<StorageAuthFailed>().having(
              (e) => e.reason,
              'reason',
              AuthFailedReason.forbidden,
            ),
          ),
        );
        h.server.propfindBody = null;
        expect(await s.stat(RelPath(['x'])), isNotNull);

        // A password changed on the server afterwards: the old one gets a
        // real 401, which clears the cache, and the next call reads the new
        // saved password.
        h.server.password = 'new-pw';
        await h.secrets.writePassword('r1', 'new-pw');
        await expectLater(
          s.stat(RelPath(['x'])),
          throwsA(
            isA<StorageAuthFailed>().having(
              (e) => e.reason,
              'reason',
              AuthFailedReason.credentials,
            ),
          ),
        );
        expect(await s.stat(RelPath(['x'])), isNotNull);
      },
    );

    test('a user name with ":" is refused when the storage is made', () {
      final EndpointValid e =
          parseWebDavEndpoint(h.server.url, 'b') as EndpointValid;
      expect(
        () => WebDavStorage(
          endpoint: e.endpoint,
          username: 'a:b',
          remoteId: 'r1',
          secrets: FakeSecretStore(),
        ),
        throwsA(isA<StorageOtherError>()),
      );
    });

    test(
      'the Authorization header does not follow a redirect elsewhere',
      () async {
        // The redirect is refused, so there is no second request at all.
        final WebDavStorage s = h.make(base: 'b');
        h.server.redirect(
          'PROPFIND',
          '/dav/b/',
          'https://evil.example/dav/b/',
          302,
        );
        await expectLater(
          s.list(RelPath.root),
          throwsA(isA<StorageOtherError>()),
        );
        expect(h.server.requests, hasLength(1));
      },
    );
  });

  group('certificates', () {
    // webdav-tls: a certificate the system does not trust is a question for
    // the user, with the certificate's details, not a plain error (WT3.1).
    for (final (String cert, String why) in <(String, String)>[
      ('other_server', 'signed by an authority the client does not trust'),
      ('expired_server', 'expired'),
      ('wrong_host_server', 'for another host name'),
    ]) {
      test('a certificate $why asks for trust, not retryable', () async {
        final DavHarness h = await DavHarness.start(cert: cert);
        addTearDown(h.close);
        final WebDavStorage s = h.make(base: 'b');
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            isA<StorageTrustRequired>()
                .having(
                  (e) => e.problem,
                  'problem',
                  TrustProblem.certificateUntrusted,
                )
                .having(
                  (e) => e.presented?.sha256,
                  'fingerprint',
                  File('${FakeWebDavServer.fixtureDir}/$cert.sha256')
                      .readAsStringSync()
                      .trim(),
                )
                .having((e) => e.pinned, 'pinned', isNull)
                .having((e) => e.message, 'message', contains('certificate')),
          ),
        );
        expect(h.server.requests, isEmpty);
      });
    }

    test('the system trust store does not know the test authority', () async {
      final DavHarness h = await DavHarness.start();
      addTearDown(h.close);
      final WebDavStorage s = h.make(base: 'b', clientFactory: HttpClient.new);
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          isA<StorageTrustRequired>().having(
            (e) => e.presented?.issuer,
            'issuer',
            '/CN=Save Sync test CA',
          ),
        ),
      );
    });

    test('a certificate failure without a captured certificate keeps the '
        'webdav-remote mapping', () {
      final StorageException e = mapTransportError(
        const HandshakeException('CERTIFICATE_VERIFY_FAILED: whatever'),
        host: 'h',
      );
      expect(e, isA<StorageOtherError>());
    });
  });

  group('network failures', () {
    test('the cause of a transport error keeps only its type', () {
      // dart:io puts the request URI in HttpException, and the path of the
      // address can hold the user name (WD4.5).
      final StorageException e = mapTransportError(
        HttpException(
          'Connection closed',
          uri: Uri.parse('https://h/remote.php/dav/files/alice/x'),
        ),
        host: 'h',
      );
      expect(e, isA<StorageNetworkError>());
      expect('${e.cause}', 'HttpException');
    });

    late DavHarness h;
    setUp(() async => h = await DavHarness.start());
    tearDown(() => h.close());

    test(
      'a closed port is a StorageNetworkError that names the host',
      () async {
        final ServerSocket ss = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final int port = ss.port;
        await ss.close();
        final WebDavStorage s = h.make(url: 'https://127.0.0.1:$port/');
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            isA<StorageNetworkError>().having(
              (e) => e.message,
              'message',
              contains('Could not reach the server 127.0.0.1'),
            ),
          ),
        );
      },
    );

    test(
      'a failure writes one log entry without URL, user or password',
      () async {
        final InMemoryOperationLog log = InMemoryOperationLog();
        final WebDavStorage s = h.make(base: 'b', log: log);
        h.server.forceStatus('PROPFIND', 503);
        await expectLater(
          s.list(RelPath.root),
          throwsA(isA<StorageNetworkError>()),
        );
        final List<LogEntry> l = await log.read();
        expect(l, hasLength(1));
        expect(l.single.level, LogLevel.warning);
        expect(l.single.operation, 'webdav.request');
        expect(l.single.fields, <String, String>{
          'method': 'PROPFIND',
          'status': '503',
          'error': 'StorageNetworkError',
        });
      },
    );

    test('successful calls write no log entry', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      final WebDavStorage s = h.make(base: 'b', log: log);
      await s.list(RelPath.root);
      await s.createFolder(RelPath(['x']));
      expect(await log.read(), isEmpty);
    });

    test('a cancel is not logged as a failure', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      final WebDavStorage s = h.make(base: 'b', log: log);
      final CancelToken t = CancelToken()..cancel();
      await expectLater(
        s.list(RelPath.root, cancel: t),
        throwsA(isA<StorageCancelled>()),
      );
      expect(await log.read(), isEmpty);
    });
  });

  group('time limits', () {
    late DavHarness h;
    setUp(() async => h = await DavHarness.start());
    tearDown(() => h.close());

    Matcher timeout() => throwsA(
      isA<StorageNetworkError>().having(
        (e) => e.message,
        'message',
        contains('did not answer in time'),
      ),
    );

    test('no reply to a PROPFIND', () async {
      final WebDavStorage s = h.make(base: 'b', limits: _fast);
      h.server.stall('PROPFIND');
      final Stopwatch sw = Stopwatch()..start();
      await expectLater(s.list(RelPath.root), timeout());
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('no reply to a PUT after the last byte', () async {
      final WebDavStorage s = h.make(base: 'b', limits: _fast);
      h.server.stall('PUT');
      await expectLater(
        s.upload(RelPath(['f']), _bytes(<int>[1, 2]), length: 2),
        timeout(),
      );
    });

    test('a download that stops sending', () async {
      final WebDavStorage s = h.make(base: 'b', limits: _fast);
      h.server.putFile(<String>['b', 'f'], List<int>.filled(5000, 7));
      h.server.stallGetAfter(1000);
      int got = 0;
      Object? err;
      try {
        await for (final List<int> c in s.download(RelPath(['f']))) {
          got += c.length;
        }
      } catch (e) {
        err = e;
      }
      expect(got, 1000);
      expect(err, isA<StorageNetworkError>());
    });

    test('a connection that never finishes the TLS handshake', () async {
      final ServerSocket ss = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final List<Socket> held = <Socket>[];
      ss.listen(held.add);
      addTearDown(() async {
        for (final Socket x in held) {
          x.destroy();
        }
        await ss.close();
      });
      final WebDavStorage s = h.make(
        url: 'https://127.0.0.1:${ss.port}/',
        limits: _fast,
      );
      final Stopwatch sw = Stopwatch()..start();
      await expectLater(s.list(RelPath.root), timeout());
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });
  });

  group('cancel ends the call within a second in every state', () {
    late DavHarness h;
    setUp(() async => h = await DavHarness.start());
    tearDown(() => h.close());

    Future<void> cancelAfter(
      CancelToken t,
      Future<Object?> call,
      Duration d,
    ) async {
      final Stopwatch sw = Stopwatch();
      Timer(d, () {
        sw.start();
        t.cancel();
      });
      await expectLater(call, throwsA(isA<StorageCancelled>()));
      expect(sw.elapsedMilliseconds, lessThan(1000));
    }

    test('while connecting', () async {
      final ServerSocket ss = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final List<Socket> held = <Socket>[];
      ss.listen(held.add);
      addTearDown(() async {
        for (final Socket x in held) {
          x.destroy();
        }
        await ss.close();
      });
      final WebDavStorage s = h.make(url: 'https://127.0.0.1:${ss.port}/');
      final CancelToken t = CancelToken();
      await cancelAfter(
        t,
        s.list(RelPath.root, cancel: t),
        const Duration(milliseconds: 200),
      );
    });

    test('an upload cancelled while connecting sends no cleanup', () async {
      // No PUT byte was written, so a DELETE could only remove a file that
      // was there before. A second connection would be that DELETE.
      final ServerSocket ss = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final List<Socket> held = <Socket>[];
      ss.listen(held.add);
      addTearDown(() async {
        for (final Socket x in held) {
          x.destroy();
        }
        await ss.close();
      });
      final WebDavStorage s = h.make(url: 'https://127.0.0.1:${ss.port}/');
      final CancelToken t = CancelToken();
      await cancelAfter(
        t,
        s.upload(RelPath(['f']), _bytes(<int>[1, 2, 3]), length: 3, cancel: t),
        const Duration(milliseconds: 200),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(held, hasLength(1));
    });

    test('while waiting for the reply', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.stall('PROPFIND');
      final CancelToken t = CancelToken();
      await cancelAfter(
        t,
        s.list(RelPath.root, cancel: t),
        const Duration(milliseconds: 200),
      );
    });

    test('while sending', () async {
      final WebDavStorage s = h.make(base: 'b');
      final CancelToken t = CancelToken();
      Stream<List<int>> slow() async* {
        for (int i = 0; i < 1000; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          yield List<int>.filled(1024, 1);
        }
      }

      await cancelAfter(
        t,
        s.upload(RelPath(['f']), slow(), length: 1024 * 1000, cancel: t),
        const Duration(milliseconds: 300),
      );
    });

    test('while receiving', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.putFile(<String>['b', 'f'], List<int>.filled(5000, 7));
      h.server.stallGetAfter(1000);
      final CancelToken t = CancelToken();
      await cancelAfter(
        t,
        s.download(RelPath(['f']), cancel: t).drain<Object?>(),
        const Duration(milliseconds: 300),
      );
    });
  });
}
