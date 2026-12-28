/// Server certificates that the user can trust for a WebDAV remote (spec
/// `webdav-tls`, design 4.2). Only public data: no private key ever.
library;

import 'package:meta/meta.dart';

import 'json_helpers.dart';

final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// True when [s] is 64 lower-case hex digits.
bool isSha256Hex(String s) => _sha256Hex.hasMatch(s);

/// "AB:CD:…": 32 upper-case hex pairs, the way browsers and
/// `openssl x509 -fingerprint -sha256` show a fingerprint.
String formatFingerprint(String sha256) {
  if (!isSha256Hex(sha256)) {
    throw ArgumentError.value(sha256, 'sha256', 'not 64 lower-case hex digits');
  }
  final StringBuffer b = StringBuffer();
  for (int i = 0; i < 64; i += 2) {
    if (i > 0) b.write(':');
    b.write(sha256.substring(i, i + 2).toUpperCase());
  }
  return b.toString();
}

/// The certificate a server showed, as far as the app needs it to ask the
/// user and to pin it.
@immutable
final class CertificateInfo {
  /// SHA-256 of the DER bytes, 64 lower-case hex digits.
  final String sha256;

  /// As `dart:io` gives it, for example `/CN=synology`.
  final String subject;
  final String issuer;

  /// UTC.
  final DateTime notBefore;

  /// UTC.
  final DateTime notAfter;

  CertificateInfo({
    required this.sha256,
    required this.subject,
    required this.issuer,
    required DateTime notBefore,
    required DateTime notAfter,
  }) : notBefore = notBefore.toUtc(),
       notAfter = notAfter.toUtc() {
    if (!isSha256Hex(sha256)) {
      throw ArgumentError.value(
        sha256,
        'sha256',
        'not 64 lower-case hex digits',
      );
    }
  }

  /// The subject is its own issuer. Certificates from a private authority are
  /// not self-signed but are just as unknown to the system.
  bool get selfSigned => subject == issuer;

  bool isExpiredAt(DateTime now) => now.toUtc().isAfter(notAfter);

  @override
  bool operator ==(Object other) =>
      other is CertificateInfo &&
      other.sha256 == sha256 &&
      other.subject == subject &&
      other.issuer == issuer &&
      other.notBefore == notBefore &&
      other.notAfter == notAfter;

  @override
  int get hashCode => Object.hash(sha256, subject, issuer, notBefore, notAfter);

  /// No subject: it often names a host (WT6.1).
  @override
  String toString() => 'CertificateInfo(${sha256.substring(0, 8)}…)';
}

/// A certificate the user trusted for one remote. The client accepts that
/// certificate, and only that one, while the remote's address has [origin]
/// (design 3.1, 3.4).
@immutable
final class CertificatePin {
  /// `https://host:port` it was trusted for (see `webDavOrigin`).
  final String origin;
  final String sha256;

  /// For display only. The client compares only [sha256].
  final String subject;
  final String issuer;
  final DateTime notAfter;

  CertificatePin({
    required this.origin,
    required this.sha256,
    required this.subject,
    required this.issuer,
    required DateTime notAfter,
  }) : notAfter = notAfter.toUtc() {
    if (!isSha256Hex(sha256)) {
      throw ArgumentError.value(
        sha256,
        'sha256',
        'not 64 lower-case hex digits',
      );
    }
  }

  factory CertificatePin.of(CertificateInfo info, {required String origin}) =>
      CertificatePin(
        origin: origin,
        sha256: info.sha256,
        subject: info.subject,
        issuer: info.issuer,
        notAfter: info.notAfter,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'origin': origin,
    'sha256': sha256,
    'subject': subject,
    'issuer': issuer,
    'notAfter': notAfter.toIso8601String(),
  };

  factory CertificatePin.fromJson(Map<String, Object?> json) {
    final String sha = requireString(json, 'sha256');
    if (!isSha256Hex(sha)) {
      throw const FormatException('"sha256" must be 64 lower-case hex digits');
    }
    final DateTime? notAfter = DateTime.tryParse(
      requireString(json, 'notAfter'),
    );
    if (notAfter == null) {
      throw const FormatException('"notAfter" must be a date');
    }
    return CertificatePin(
      origin: requireString(json, 'origin'),
      sha256: sha,
      subject: requireString(json, 'subject'),
      issuer: requireString(json, 'issuer'),
      notAfter: notAfter,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CertificatePin &&
      other.origin == origin &&
      other.sha256 == sha256 &&
      other.subject == subject &&
      other.issuer == issuer &&
      other.notAfter == notAfter;

  @override
  int get hashCode => Object.hash(origin, sha256, subject, issuer, notAfter);

  @override
  String toString() => 'CertificatePin(${sha256.substring(0, 8)}…)';
}
