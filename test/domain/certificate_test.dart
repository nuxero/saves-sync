import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/certificate.dart';

void main() {
  final String sha = List<String>.generate(32, (int i) {
    return i.toRadixString(16).padLeft(2, '0');
  }).join();

  CertificateInfo info({String? subject, String? issuer}) => CertificateInfo(
    sha256: sha,
    subject: subject ?? '/CN=nas',
    issuer: issuer ?? '/CN=nas',
    notBefore: DateTime.utc(2025),
    notAfter: DateTime.utc(2026),
  );

  group('formatFingerprint', () {
    test('32 upper-case pairs with colons', () {
      final String f = formatFingerprint(sha);
      expect(f, startsWith('00:01:02:03:'));
      expect(f, endsWith(':1E:1F'));
      expect(f.split(':'), hasLength(32));
    });
    test('refuses anything but 64 lower-case hex digits', () {
      for (final String s in <String>[
        '',
        sha.substring(2),
        sha.toUpperCase(),
        '${sha.substring(1)}g',
        '$sha ',
      ]) {
        expect(() => formatFingerprint(s), throwsArgumentError, reason: s);
      }
    });
  });

  group('CertificateInfo', () {
    test('self-signed when subject equals issuer', () {
      expect(info().selfSigned, isTrue);
      expect(info(issuer: '/CN=Some CA').selfSigned, isFalse);
    });
    test('expiry', () {
      expect(info().isExpiredAt(DateTime.utc(2025, 6)), isFalse);
      expect(info().isExpiredAt(DateTime.utc(2026, 1, 1, 0, 0, 1)), isTrue);
    });
    test('dates are kept in UTC', () {
      final CertificateInfo i = CertificateInfo(
        sha256: sha,
        subject: 's',
        issuer: 'i',
        notBefore: DateTime(2025),
        notAfter: DateTime(2026),
      );
      expect(i.notBefore.isUtc, isTrue);
      expect(i.notAfter.isUtc, isTrue);
    });
    test('a bad fingerprint is refused', () {
      expect(
        () => CertificateInfo(
          sha256: 'abc',
          subject: 's',
          issuer: 'i',
          notBefore: DateTime.utc(2025),
          notAfter: DateTime.utc(2026),
        ),
        throwsArgumentError,
      );
    });
    test('toString holds neither subject nor issuer', () {
      final String t = info(subject: '/CN=secret.host').toString();
      expect(t, isNot(contains('secret.host')));
    });
  });

  group('CertificatePin', () {
    final CertificatePin pin = CertificatePin.of(
      info(),
      origin: 'https://nas:443',
    );
    test('JSON round trip', () {
      final CertificatePin back = CertificatePin.fromJson(pin.toJson());
      expect(back, pin);
      expect(back.hashCode, pin.hashCode);
      expect(back.notAfter.isUtc, isTrue);
    });
    test('copies the certificate fields', () {
      expect(pin.sha256, sha);
      expect(pin.subject, '/CN=nas');
      expect(pin.notAfter, DateTime.utc(2026));
    });
    test('fromJson refuses bad shapes with FormatException', () {
      final Map<String, Object?> good = pin.toJson();
      for (final Map<String, Object?> bad in <Map<String, Object?>>[
        <String, Object?>{...good, 'sha256': 'ABC'},
        <String, Object?>{...good, 'sha256': sha.toUpperCase()},
        <String, Object?>{...good, 'notAfter': 'soon'},
        <String, Object?>{...good, 'origin': 3},
        <String, Object?>{...good}..remove('subject'),
      ]) {
        expect(
          () => CertificatePin.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });
  });
}
