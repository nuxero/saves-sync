// Runs against a real `rclone serve webdav` with a self-signed certificate and
// over plain HTTP (spec webdav-tls, design 9.4). The test starts and restarts
// rclone itself, because the "changed certificate" case needs a restart with
// another certificate on the same port.
//
// Skipped unless WEBDAV_RCLONE_BIN names the rclone binary. When it is set and
// rclone does not start, the tests fail. The variable is not called RCLONE_*,
// because rclone reads every RCLONE_* variable as a flag.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_services.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/remote_storage_contract.dart';

final String? _bin = Platform.environment['WEBDAV_RCLONE_BIN'];
const String _fixtures = 'test/fixtures/webdav';

String _sha(String stem) =>
    File('$_fixtures/$stem.sha256').readAsStringSync().trim();

/// One `rclone serve webdav` process over a temporary folder.
final class _Rclone {
  _Rclone._(this.port, this.dir, this.password);

  final int port;
  final Directory dir;
  final String password;
  Process? _p;
  final StringBuffer _log = StringBuffer();

  static Future<_Rclone> create() async {
    final ServerSocket probe = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final int port = probe.port;
    await probe.close();
    final Random r = Random.secure();
    final String pw = List<String>.generate(
      16,
      (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return _Rclone._(
      port,
      Directory.systemTemp.createTempSync('rclone_tls'),
      pw,
    );
  }

  /// Starts rclone with fixture [cert], or over plain HTTP when null.
  Future<void> start({String? cert}) async {
    await stop();
    final Process p = await Process.start(_bin!, <String>[
      'serve',
      'webdav',
      dir.path,
      '--addr',
      '127.0.0.1:$port',
      if (cert != null) ...<String>[
        '--cert',
        '$_fixtures/$cert.pem',
        '--key',
        '$_fixtures/$cert.key',
      ],
      '--user',
      'test',
      '--pass',
      password,
    ]);
    p.stdout.listen((List<int> b) => _log.write(String.fromCharCodes(b)));
    p.stderr.listen((List<int> b) => _log.write(String.fromCharCodes(b)));
    _p = p;
    for (int i = 0; i < 100; i++) {
      try {
        final Socket s = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
        );
        s.destroy();
        return;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    await stop();
    fail('rclone did not start:\n$_log');
  }

  Future<void> stop() async {
    final Process? p = _p;
    _p = null;
    if (p == null) return;
    p.kill();
    await p.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }

  Future<void> dispose() async {
    await stop();
    dir.deleteSync(recursive: true);
  }

  String url({required bool tls}) =>
      '${tls ? 'https' : 'http'}://127.0.0.1:$port/';
}

Future<FakeSecretStore> _secrets(_Rclone r) async {
  final FakeSecretStore s = FakeSecretStore();
  await s.writePassword('r1', r.password);
  return s;
}

WebDavRemote _remote(_Rclone r, {required bool tls, String? base}) =>
    WebDavRemote(
      id: 'r1',
      name: 'rclone',
      url: r.url(tls: tls),
      basePath: base,
      username: 'test',
    );

int _n = 0;

/// A storage with a fresh, empty base folder, built from [remote] with that
/// base path.
Future<RemoteStorage> _fresh(_Rclone r, WebDavRemote remote) async {
  final String name = 't-${DateTime.now().microsecondsSinceEpoch}-${_n++}';
  final FakeSecretStore secrets = await _secrets(r);
  await createWebDavStorage(
    remote,
    secrets: secrets,
  ).createFolder(RelPath([name]));
  return createWebDavStorage(
    WebDavRemote(
      id: remote.id,
      name: remote.name,
      url: remote.url,
      basePath: name,
      username: remote.username,
      plainHttpConfirmedFor: remote.plainHttpConfirmedFor,
      trustedCertificate: remote.trustedCertificate,
    ),
    secrets: secrets,
  );
}

/// The first error of [op] that is not a network error. The first request
/// after a restart can hit a pooled connection that rclone closed.
Future<Object?> _firstNonNetworkError(Future<Object?> Function() op) async {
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
  if (_bin == null) {
    test('rclone TLS tests', () {}, skip: 'WEBDAV_RCLONE_BIN is not set');
    return;
  }

  group('rclone with a self-signed certificate', () {
    late _Rclone r;
    late WebDavRemote pinned;
    setUpAll(() async {
      r = await _Rclone.create();
      await r.start(cert: 'self_signed');
      Object? err;
      try {
        await createWebDavStorage(
          _remote(r, tls: true),
          secrets: await _secrets(r),
        ).list(RelPath.root);
      } catch (e) {
        err = e;
      }
      expect(err, isA<StorageTrustRequired>());
      pinned = _remote(
        r,
        tls: true,
      ).trustCertificate((err! as StorageTrustRequired).presented!);
    });
    tearDownAll(() => r.dispose());

    test('untrusted without a pin, with the fixture fingerprint', () async {
      await expectLater(
        createWebDavStorage(
          _remote(r, tls: true),
          secrets: await _secrets(r),
        ).list(RelPath.root),
        throwsA(
          isA<StorageTrustRequired>()
              .having(
                (e) => e.problem,
                'problem',
                TrustProblem.certificateUntrusted,
              )
              .having(
                (e) => e.presented?.sha256,
                'sha256',
                _sha('self_signed'),
              ),
        ),
      );
    });

    group('pinned', () {
      remoteStorageContract(() => _fresh(r, pinned));
    });

    test('testRemoteStorage passes when pinned', () async {
      final ConnectionTestResult res = await testRemoteStorage(
        await _fresh(r, pinned),
      );
      expect(res.ok, isTrue, reason: '${res.firstError}');
    });

    test('a restart with the renewed certificate is certificateChanged, '
        'and the old one works again', () async {
      final RemoteStorage s = createWebDavStorage(
        pinned,
        secrets: await _secrets(r),
      );
      await s.list(RelPath.root);
      await r.start(cert: 'self_signed_renewed');
      expect(
        await _firstNonNetworkError(() => s.list(RelPath.root)),
        isA<StorageTrustRequired>()
            .having(
              (e) => e.problem,
              'problem',
              TrustProblem.certificateChanged,
            )
            .having(
              (e) => e.presented?.sha256,
              'presented',
              _sha('self_signed_renewed'),
            )
            .having((e) => e.pinned?.sha256, 'pinned', _sha('self_signed')),
      );
      await r.start(cert: 'self_signed');
      expect(await _firstNonNetworkError(() => s.list(RelPath.root)), isNull);
    });
  });

  group('rclone over plain HTTP', () {
    late _Rclone r;
    setUpAll(() async {
      r = await _Rclone.create();
      await r.start();
    });
    tearDownAll(() => r.dispose());

    test('without a confirmation every call refuses before sending', () async {
      await expectLater(
        createWebDavStorage(
          _remote(r, tls: false),
          secrets: await _secrets(r),
        ).list(RelPath.root),
        throwsA(
          isA<StorageTrustRequired>().having(
            (e) => e.problem,
            'problem',
            TrustProblem.plainHttpNotConfirmed,
          ),
        ),
      );
    });

    group('confirmed', () {
      remoteStorageContract(
        () => _fresh(r, _remote(r, tls: false).confirmPlainHttp()),
      );
    });

    test('testRemoteStorage passes when confirmed', () async {
      final ConnectionTestResult res = await testRemoteStorage(
        await _fresh(r, _remote(r, tls: false).confirmPlainHttp()),
      );
      expect(res.ok, isTrue, reason: '${res.firstError}');
    });
  });
}
