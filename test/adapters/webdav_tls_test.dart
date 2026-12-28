// Spec webdav-tls: certificates the system does not trust, pinned
// certificates, and certificates that change (design 9.3).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_services.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_webdav_server.dart';
import '../fakes/remote_storage_contract.dart';
import '../fakes/webdav_harness.dart';

String fixtureSha(String stem) =>
    File('${FakeWebDavServer.fixtureDir}/$stem.sha256')
        .readAsStringSync()
        .trim();

/// A pin of fixture [stem] for the server's address.
CertificatePin pinOf(String stem, FakeWebDavServer server) => CertificatePin(
  origin: 'https://127.0.0.1:${server.port}',
  sha256: fixtureSha(stem),
  subject: '/CN=localhost',
  issuer: '/CN=localhost',
  notAfter: DateTime.utc(2046),
);

Matcher trustProblem(TrustProblem p, {String? presented, String? pinned}) =>
    isA<StorageTrustRequired>()
        .having((e) => e.problem, 'problem', p)
        .having((e) => e.presented?.sha256, 'presented', presented ?? anything)
        .having(
          (e) => e.pinned?.sha256,
          'pinned',
          pinned ?? (p == TrustProblem.certificateChanged ? isNotNull : isNull),
        );

Stream<List<int>> chunks(List<int> b, [int size = 256 * 1024]) async* {
  for (int i = 0; i < b.length; i += size) {
    yield b.sublist(i, min(i + size, b.length));
  }
}

Future<List<int>> readAll(Stream<List<int>> s) async {
  final BytesBuilder b = BytesBuilder();
  await for (final List<int> c in s) {
    b.add(c);
  }
  return b.takeBytes();
}

List<int> pattern(int n) => List<int>.generate(n, (int i) => (i * 31) % 251);

/// Calls [op] until it fails with something other than a network error. The
/// first call after a restart can hit a pooled connection that the server
/// closed (design 6, spike point f).
Future<Object?> firstNonNetworkError(Future<Object?> Function() op) async {
  for (int i = 0; i < 3; i++) {
    try {
      await op();
      return null;
    } on StorageNetworkError {
      continue;
    } catch (e) {
      return e;
    }
  }
  return 'only network errors';
}

void main() {
  group('no pin, self-signed server', () {
    late DavHarness h;
    setUp(() async => h = await DavHarness.start(cert: 'self_signed'));
    tearDown(() => h.close());

    test('is untrusted, with the fixture details, and nothing reaches the '
        'server', () async {
      final WebDavStorage s = h.make(base: 'b');
      Object? err;
      try {
        await s.list(RelPath.root);
      } catch (e) {
        err = e;
      }
      expect(
        err,
        trustProblem(
          TrustProblem.certificateUntrusted,
          presented: fixtureSha('self_signed'),
        ),
      );
      final StorageTrustRequired t = err! as StorageTrustRequired;
      expect(t.presented!.subject, '/CN=localhost');
      expect(t.presented!.selfSigned, isTrue);
      expect(t, isNot(isA<StorageNetworkError>()));
      expect(h.server.requests, isEmpty);
    });

    test('parallel calls all get the certificate details (review)', () async {
      final WebDavStorage s = h.make(base: 'b');
      final List<Object?> errors = await Future.wait(
        List<Future<Object?>>.generate(
          24,
          (int i) => s
              .stat(RelPath(['f$i']))
              .then<Object?>((_) => null, onError: (Object e) => e),
        ),
      );
      expect(
        errors,
        everyElement(
          trustProblem(
            TrustProblem.certificateUntrusted,
            presented: fixtureSha('self_signed'),
          ),
        ),
      );
    });

    test('every operation gives the same answer', () async {
      final WebDavStorage s = h.make(base: 'b');
      final RelPath f = RelPath(['f']);
      final List<Future<Object?> Function()> ops = <Future<Object?> Function()>[
        () => s.list(RelPath.root),
        () => s.stat(f),
        () => s.createFolder(RelPath(['d'])),
        () => s.upload(f, chunks(pattern(10)), length: 10),
        () => readAll(s.download(f)),
        () => s.rename(f, RelPath(['g'])),
        () => s.delete(f),
      ];
      for (final Future<Object?> Function() op in ops) {
        await expectLater(
          op(),
          throwsA(trustProblem(TrustProblem.certificateUntrusted)),
        );
      }
      expect(h.server.requests, isEmpty);
    });

    test('testRemoteStorage reports it at the first step', () async {
      final ConnectionTestResult r = await testRemoteStorage(h.make(base: 'b'));
      expect(r.ok, isFalse);
      expect(r.steps.single.step, ConnectionStep.values.first);
      expect(r.firstError, trustProblem(TrustProblem.certificateUntrusted));
    });
  });

  group('pinned self-signed certificate', () {
    late DavHarness h;
    setUpAll(() async => h = await DavHarness.start(cert: 'self_signed'));
    tearDownAll(() => h.close());

    group('contract', () {
      remoteStorageContract(
        () => h.make(trust: DavTrust.pinned(pinOf('self_signed', h.server))),
      );
    });

    test('testRemoteStorage passes and leaves nothing', () async {
      final WebDavStorage s = h.make(
        base: 'ct',
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
      );
      final ConnectionTestResult r = await testRemoteStorage(s);
      expect(r.ok, isTrue, reason: '${r.firstError}');
      expect(await s.list(RelPath.root), isEmpty);
    });

    test(
      'a 20 MiB upload and download stream over the pinned connection',
      () async {
        final WebDavStorage s = h.make(
          base: 'big',
          trust: DavTrust.pinned(pinOf('self_signed', h.server)),
        );
        final List<int> data = pattern(20 * 1024 * 1024);
        final RelPath f = RelPath(['big.sav']);
        await s.upload(f, chunks(data), length: data.length);
        expect(await readAll(s.download(f)), data);
      },
    );

    test(
      'a dropped connection: network error, no DELETE, retry replaces',
      () async {
        final WebDavStorage s = h.make(
          base: 'drop',
          trust: DavTrust.pinned(pinOf('self_signed', h.server)),
        );
        final RelPath f = RelPath(['f.sav']);
        final List<int> data = pattern(6 * 1024 * 1024);
        final int deletesBefore = h.server.requestsOf('DELETE').length;
        h.server.dropPutAfter(2 * 1024 * 1024);
        addTearDown(h.server.clearFaults);
        await expectLater(
          s.upload(f, chunks(data), length: data.length),
          throwsA(isA<StorageNetworkError>()),
        );
        expect(h.server.requestsOf('DELETE'), hasLength(deletesBefore));
        h.server.clearFaults();
        await s.upload(f, chunks(data), length: data.length);
        expect(h.server.fileBytes(['drop', 'f.sav']), data);
      },
    );

    test('a cancel during the upload body ends the call', () async {
      final WebDavStorage s = h.make(
        base: 'cancel',
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
      );
      final CancelToken t = CancelToken();
      final List<int> data = pattern(30 * 1024 * 1024);
      final Stopwatch w = Stopwatch()..start();
      final Future<void> up = s.upload(
        RelPath(['c.sav']),
        chunks(data, 64 * 1024),
        length: data.length,
        cancel: t,
        onProgress: (int sent) {
          if (sent > 1024 * 1024) t.cancel();
        },
      );
      await expectLater(up, throwsA(isA<StorageCancelled>()));
      expect(w.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('a cancel during the download ends the stream', () async {
      final WebDavStorage s = h.make(
        base: 'cdl',
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
      );
      final RelPath f = RelPath(['d.sav']);
      final List<int> data = pattern(8 * 1024 * 1024);
      await s.upload(f, chunks(data), length: data.length);
      final CancelToken t = CancelToken();
      int got = 0;
      await expectLater(
        s.download(f, cancel: t).forEach((List<int> c) {
          got += c.length;
          if (got > 1024 * 1024) t.cancel();
        }),
        throwsA(isA<StorageCancelled>()),
      );
    });
  });

  group('pins that do not match', () {
    test('a renewed certificate is certificateChanged on every call', () async {
      final DavHarness h = await DavHarness.start(cert: 'self_signed_renewed');
      addTearDown(h.close);
      final WebDavStorage s = h.make(
        base: 'b',
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
      );
      for (int i = 0; i < 3; i++) {
        await expectLater(
          s.list(RelPath.root),
          throwsA(
            trustProblem(
              TrustProblem.certificateChanged,
              presented: fixtureSha('self_signed_renewed'),
              pinned: fixtureSha('self_signed'),
            ),
          ),
        );
      }
      expect(h.server.requests, isEmpty);
    });

    test(
      'parallel calls to a changed certificate all get both certificates',
      () async {
        final DavHarness h = await DavHarness.start(
          cert: 'self_signed_renewed',
        );
        addTearDown(h.close);
        final WebDavStorage s = h.make(
          base: 'b',
          trust: DavTrust.pinned(pinOf('self_signed', h.server)),
        );
        final List<Object?> errors = await Future.wait(
          List<Future<Object?>>.generate(
            6,
            (int i) => s
                .list(RelPath.root)
                .then<Object?>((_) => null, onError: (Object e) => e),
          ),
        );
        expect(
          errors,
          everyElement(
            trustProblem(
              TrustProblem.certificateChanged,
              presented: fixtureSha('self_signed_renewed'),
              pinned: fixtureSha('self_signed'),
            ),
          ),
        );
      },
    );

    test(
      'a restart with another certificate in the middle of a session',
      () async {
        final DavHarness h = await DavHarness.start(cert: 'self_signed');
        addTearDown(h.close);
        final WebDavStorage s = h.make(
          base: 'b',
          trust: DavTrust.pinned(pinOf('self_signed', h.server)),
        );
        await s.createFolder(RelPath(['x']));
        expect(await s.list(RelPath.root), hasLength(1));
        await h.server.restart(cert: 'self_signed_renewed');
        final int seen = h.server.requests.length;
        expect(
          await firstNonNetworkError(() => s.list(RelPath.root)),
          trustProblem(
            TrustProblem.certificateChanged,
            presented: fixtureSha('self_signed_renewed'),
            pinned: fixtureSha('self_signed'),
          ),
        );
        // An upload after the change sends nothing and cleans up nothing.
        await expectLater(
          s.upload(
            RelPath(['u.sav']),
            chunks(pattern(5 << 20)),
            length: 5 << 20,
          ),
          throwsA(trustProblem(TrustProblem.certificateChanged)),
        );
        expect(h.server.requests, hasLength(seen));
        // Back to the pinned certificate: works again.
        await h.server.restart(cert: 'self_signed');
        expect(await firstNonNetworkError(() => s.list(RelPath.root)), isNull);
      },
    );

    test('a pinned remote refuses a certificate the trust store accepts, and '
        'does not use the client factory', () async {
      final DavHarness h = await DavHarness.start(cert: 'server');
      addTearDown(h.close);
      int factoryCalls = 0;
      final WebDavStorage s = h.make(
        base: 'b',
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
        clientFactory: () {
          factoryCalls++;
          return FakeWebDavServer.trustingClient();
        },
      );
      await expectLater(
        s.list(RelPath.root),
        throwsA(
          trustProblem(
            TrustProblem.certificateChanged,
            presented: fixtureSha('server'),
          ),
        ),
      );
      expect(factoryCalls, 0);
    });

    test(
      'a factory that accepts everything cannot turn the rule off',
      () async {
        final DavHarness h = await DavHarness.start(cert: 'self_signed');
        addTearDown(h.close);
        final WebDavStorage s = h.make(
          base: 'b',
          clientFactory: () =>
              HttpClient()..badCertificateCallback = (_, _, _) => true,
        );
        await expectLater(
          s.list(RelPath.root),
          throwsA(trustProblem(TrustProblem.certificateUntrusted)),
        );
      },
    );

    test('an expired pinned certificate is accepted (decision D2)', () async {
      final DavHarness h = await DavHarness.start(cert: 'self_signed_expired');
      addTearDown(h.close);
      final WebDavStorage s = h.make(
        base: 'b',
        trust: DavTrust.pinned(pinOf('self_signed_expired', h.server)),
      );
      expect(await s.list(RelPath.root), isEmpty);
    });

    test('the pin is bound to the port it was given for', () async {
      final DavHarness h = await DavHarness.start(cert: 'self_signed');
      addTearDown(h.close);
      final CertificatePin p = pinOf('self_signed', h.server);
      final CertificatePin otherPort = CertificatePin(
        origin: 'https://127.0.0.1:${h.server.port + 1}',
        sha256: p.sha256,
        subject: p.subject,
        issuer: p.issuer,
        notAfter: p.notAfter,
      );
      await expectLater(
        h.make(base: 'b', trust: DavTrust.pinned(otherPort)).list(RelPath.root),
        throwsA(trustProblem(TrustProblem.certificateChanged)),
      );
    });
  });

  group('createWebDavStorage applies the saved trust', () {
    late DavHarness h;
    setUp(() async => h = await DavHarness.start(cert: 'self_signed'));
    tearDown(() => h.close());

    WebDavRemote remote() => WebDavRemote(
      id: 'r1',
      name: 'NAS',
      url: h.server.url,
      basePath: 'b',
      username: h.server.username,
    );

    test('without a pin: untrusted; trusting the presented certificate '
        'makes it work', () async {
      h.server.makeDir(<String>['b']);
      Object? err;
      try {
        await createWebDavStorage(
          remote(),
          secrets: h.secrets,
        ).list(RelPath.root);
      } catch (e) {
        err = e;
      }
      expect(err, trustProblem(TrustProblem.certificateUntrusted));
      final WebDavRemote trusted = remote().trustCertificate(
        (err! as StorageTrustRequired).presented!,
      );
      expect(
        await createWebDavStorage(
          trusted,
          secrets: h.secrets,
        ).list(RelPath.root),
        isEmpty,
      );
      final ConnectionTestResult r = await testRemoteStorage(
        createWebDavStorage(trusted, secrets: h.secrets),
      );
      expect(r.ok, isTrue, reason: '${r.firstError}');
    });

    test('a pin for another origin is ignored', () async {
      final WebDavRemote stale = WebDavRemote(
        id: 'r1',
        name: 'NAS',
        url: h.server.url,
        basePath: 'b',
        username: h.server.username,
        trustedCertificate: CertificatePin(
          origin: 'https://nas.example:443',
          sha256: fixtureSha('self_signed'),
          subject: '/CN=localhost',
          issuer: '/CN=localhost',
          notAfter: DateTime.utc(2046),
        ),
      );
      await expectLater(
        createWebDavStorage(stale, secrets: h.secrets).list(RelPath.root),
        throwsA(trustProblem(TrustProblem.certificateUntrusted)),
      );
    });

    test('removing the pin goes back to system trust', () async {
      final WebDavRemote pinned = remote().trustCertificate(
        CertificateInfo(
          sha256: fixtureSha('self_signed'),
          subject: '/CN=localhost',
          issuer: '/CN=localhost',
          notBefore: DateTime.utc(2025),
          notAfter: DateTime.utc(2046),
        ),
      );
      h.server.makeDir(<String>['b']);
      expect(
        await createWebDavStorage(
          pinned,
          secrets: h.secrets,
        ).list(RelPath.root),
        isEmpty,
      );
      await expectLater(
        createWebDavStorage(
          pinned.withoutTrustedCertificate(),
          secrets: h.secrets,
        ).list(RelPath.root),
        throwsA(trustProblem(TrustProblem.certificateUntrusted)),
      );
    });
  });

  test(
    'a trust failure is logged once with the problem and no details',
    () async {
      final DavHarness h = await DavHarness.start(cert: 'self_signed_renewed');
      addTearDown(h.close);
      final InMemoryOperationLog log = InMemoryOperationLog();
      final WebDavStorage s = h.make(
        base: 'b',
        log: log,
        trust: DavTrust.pinned(pinOf('self_signed', h.server)),
      );
      await expectLater(s.stat(RelPath(['f'])), throwsA(anything));
      final List<LogEntry> entries = await log.read();
      expect(entries, hasLength(1));
      expect(entries.single.operation, 'webdav.request');
      expect(entries.single.level, LogLevel.warning);
      expect(entries.single.fields, <String, String>{
        'method': 'PROPFIND',
        'status': 'none',
        'error': 'StorageTrustRequired',
        'trust': 'certificateChanged',
      });
    },
  );
}
