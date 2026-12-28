import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/domain/models/certificate.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/webdav_harness.dart';

const String _pw = 'pw-SENTINEL-4c1d';
const String _user = 'user-SENTINEL-9e2f';

/// Keeps entries exactly as written, so the test sees what the code logged
/// and not what the redaction filter let through.
class _RawLog implements OperationLog {
  final List<String> lines = <String>[];
  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) async => lines.add('${level.name} $operation $message $fields');

  @override
  Future<List<LogEntry>> read({int? limit}) async => <LogEntry>[];
}

String _sha(String stem) =>
    File('test/fixtures/webdav/$stem.sha256').readAsStringSync().trim();

CertificatePin _pin(String stem, DavHarness h) => CertificatePin(
  origin: 'https://127.0.0.1:${h.server.port}',
  sha256: _sha(stem),
  subject: '/CN=localhost',
  issuer: '/CN=localhost',
  notAfter: DateTime.utc(2046),
);

/// Runs every operation through every fault and checks that no secret leaks.
/// [plainHttp], [cert] and [trust] choose the transport (spec `webdav-tls`,
/// WT6.3). Returns everything that was collected, for extra checks.
Future<String> _leakRun({
  bool plainHttp = false,
  String cert = 'server',
  DavTrust Function(DavHarness h)? trust,
  int minErrors = 50,
}) async {
  final DavHarness h = await DavHarness.start(
    username: _user,
    password: _pw,
    plainHttp: plainHttp,
    cert: cert,
  );
  addTearDown(h.close);
  h.server.echoAuthInErrorBody = true;
  final _RawLog log = _RawLog();
  const DavLimits fast = DavLimits(
    headers: Duration(milliseconds: 300),
    putReply: Duration(milliseconds: 300),
    downloadStall: Duration(milliseconds: 300),
    cleanup: Duration(milliseconds: 300),
  );
  final WebDavStorage s = h.make(
    base: 'b',
    log: log,
    limits: fast,
    trust: trust?.call(h),
  );
  await h.secrets.writePassword('r1', _pw);

  final List<String> texts = <String>[];
  void collect(Object e) {
    texts.add(e.toString());
    if (e is StorageException) {
      texts
        ..add(e.message)
        ..add('${e.cause}');
    }
  }

  Future<void> run(Future<Object?> Function() f) async {
    try {
      await f();
    } catch (e) {
      collect(e);
    }
  }

  final RelPath f = RelPath(['f']);
  Future<void> everything() async {
    await run(() => s.list(RelPath.root));
    await run(() => s.stat(f));
    await run(() => s.createFolder(RelPath(['d'])));
    await run(
      () => s.upload(f, Stream<List<int>>.value(<int>[1, 2]), length: 2),
    );
    await run(() => s.download(f).drain<Object?>());
    await run(() => s.rename(f, RelPath(['g'])));
    await run(() => s.delete(RelPath(['g'])));
    await run(() => testRemoteStorage(s));
    await run(
      () => s.upload(f, Stream<List<int>>.value(<int>[1, 2]), length: 5),
    );
  }

  await everything();
  for (final int code in <int>[
    207,
    301,
    400,
    401,
    403,
    404,
    405,
    409,
    412,
    413,
    423,
    500,
    501,
    503,
    507,
  ]) {
    h.server
      ..clearFaults()
      ..forceStatus('PROPFIND', code)
      ..forceStatus('MKCOL', code)
      ..forceStatus('PUT', code)
      ..forceStatus('GET', code)
      ..forceStatus('MOVE', code)
      ..forceStatus('DELETE', code, body: 'echo $code');
    await h.secrets.writePassword('r1', _pw);
    await everything();
  }
  // Network faults.
  h.server
    ..clearFaults()
    ..dropPutAfter(10)
    ..dropGetAfter(1)
    ..stall('PROPFIND');
  h.server.putFile(['b', 'f'], List<int>.filled(100, 1));
  await everything();
  // No password and a wrong password.
  await h.secrets.deletePassword('r1');
  h.server.clearFaults();
  await everything();
  await h.secrets.writePassword('r1', 'wrong');
  await everything();

  final String joined = <String>[...texts, ...log.lines].join('\n');
  final String basic = base64.encode(utf8.encode('$_user:$_pw'));
  expect(
    texts.length,
    greaterThan(minErrors),
    reason: 'the test hit many errors',
  );
  expect(log.lines, isNotEmpty);
  expect(joined, isNot(contains(_pw)));
  expect(joined, isNot(contains(_user)));
  expect(joined, isNot(contains(basic)));
  expect(joined.toLowerCase(), isNot(contains('authorization')));
  expect(joined.toLowerCase(), isNot(contains('basic ')));
  // No certificate details in messages or logs (WT6.1, WT6.2).
  expect(joined, isNot(contains('CN=')));
  for (final String stem in <String>[
    cert,
    'self_signed',
    'self_signed_renewed',
  ]) {
    expect(joined, isNot(contains(_sha(stem))));
    expect(joined, isNot(contains(formatFingerprint(_sha(stem)))));
  }
  return '${log.lines.join('\n')}\n${texts.join('\n')}';
}

void main() {
  test(
    'no password, user name or header in any log, message or cause',
    () => _leakRun(),
  );

  group('webdav-tls transports', () {
    test('confirmed http://', () => _leakRun(plainHttp: true));
    test(
      'pinned self-signed certificate',
      () => _leakRun(
        cert: 'self_signed',
        trust: (DavHarness h) => DavTrust.pinned(_pin('self_signed', h)),
      ),
    );
  });

  group('webdav-tls trust problems', () {
    test('certificate untrusted', () async {
      final String all = await _leakRun(cert: 'self_signed', minErrors: 20);
      expect(all, contains('trust: certificateUntrusted'));
    });
    test('certificate changed', () async {
      final String all = await _leakRun(
        cert: 'self_signed_renewed',
        trust: (DavHarness h) => DavTrust.pinned(_pin('self_signed', h)),
        minErrors: 20,
      );
      expect(all, contains('trust: certificateChanged'));
    });
    test('http:// not confirmed', () async {
      final String all = await _leakRun(
        plainHttp: true,
        trust: (_) => const DavTrust.system(),
        minErrors: 20,
      );
      expect(all, contains('trust: plainHttpNotConfirmed'));
    });
  });

  test('adapters never read a whole body into memory', () {
    final List<String> bad = <String>[];
    for (final File f
        in Directory('lib/adapters')
            .listSync()
            .whereType<File>()
            .where((File x) => p.basename(x.path).startsWith('webdav_'))) {
      final String text = f.readAsStringSync();
      for (final String banned in <String>[
        'consolidateHttpClientResponseBytes',
        'readAsBytes',
        'readAsString',
        'BytesBuilder',
        '.toBytes(',
        'transform(utf8.decoder)',
      ]) {
        if (text.contains(banned)) bad.add('${f.path}: $banned');
      }
    }
    expect(bad, isEmpty);
  });
}
