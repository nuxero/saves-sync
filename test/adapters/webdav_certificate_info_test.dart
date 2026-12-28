import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_trust.dart';
import 'package:save_sync/domain/models/certificate.dart';

const String _dir = 'test/fixtures/webdav';

/// The certificate a server with fixture [stem] presents, as `dart:io` gives
/// it to the callback.
Future<X509Certificate> presentedBy(String stem) async {
  final HttpServer s = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    SecurityContext(withTrustedRoots: false)
      ..useCertificateChain('$_dir/$stem.pem')
      ..usePrivateKey('$_dir/$stem.key'),
  );
  s.listen((HttpRequest r) => r.response.close());
  X509Certificate? seen;
  final HttpClient c =
      HttpClient(context: SecurityContext(withTrustedRoots: false))
        ..badCertificateCallback = (X509Certificate cert, String _, int _) {
          seen = cert;
          return true;
        };
  try {
    final HttpClientRequest rq = await c.getUrl(
      Uri.parse('https://127.0.0.1:${s.port}/'),
    );
    await (await rq.close()).drain<void>();
  } finally {
    c.close(force: true);
    await s.close(force: true);
  }
  return seen!;
}

void main() {
  const List<String> stems = <String>[
    'server',
    'other_server',
    'expired_server',
    'wrong_host_server',
    'self_signed',
    'self_signed_renewed',
    'self_signed_expired',
  ];

  group('certificateInfoOf matches the Python fingerprints', () {
    for (final String stem in stems) {
      test(stem, () async {
        final CertificateInfo i = certificateInfoOf(await presentedBy(stem));
        expect(i.sha256, File('$_dir/$stem.sha256').readAsStringSync().trim());
        expect(isSha256Hex(i.sha256), isTrue);
        expect(i.notBefore.isUtc, isTrue);
      });
    }
  });

  test('subject, issuer and self-signed flag', () async {
    final CertificateInfo self = certificateInfoOf(
      await presentedBy('self_signed'),
    );
    expect(self.subject, '/CN=localhost');
    expect(self.selfSigned, isTrue);
    final CertificateInfo leaf = certificateInfoOf(await presentedBy('server'));
    expect(leaf.issuer, '/CN=Save Sync test CA');
    expect(leaf.selfSigned, isFalse);
  });

  test('expired fixtures are expired, the others are not', () async {
    final DateTime now = DateTime.now().toUtc();
    expect(
      certificateInfoOf(await presentedBy('self_signed_expired'))
          .isExpiredAt(now),
      isTrue,
    );
    expect(
      certificateInfoOf(await presentedBy('self_signed')).isExpiredAt(now),
      isFalse,
    );
  });

  test(
    'renewed certificate has the same subject and another fingerprint',
    () async {
      final CertificateInfo a = certificateInfoOf(
        await presentedBy('self_signed'),
      );
      final CertificateInfo b = certificateInfoOf(
        await presentedBy('self_signed_renewed'),
      );
      expect(b.subject, a.subject);
      expect(b.sha256, isNot(a.sha256));
    },
  );
}
