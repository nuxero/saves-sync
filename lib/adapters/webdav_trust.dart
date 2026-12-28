/// Which certificates and schemes a WebDAV remote accepts (spec `webdav-tls`,
/// design 5.1 and 5.2). The one place that decides about a server
/// certificate: every request of a `WebDavStorage` goes through the
/// [HttpClient] made here.
library;

import 'dart:io';

import 'package:cryptography/dart.dart';

import '../domain/models/certificate.dart';
import '../domain/models/remote.dart';
import '../domain/rules/webdav_endpoint.dart';

/// The trust rule of one remote.
sealed class DavTrust {
  const DavTrust();

  /// `https://`, validated with the system trust store.
  const factory DavTrust.system() = SystemTrust;

  /// `https://`, only this certificate (decision D1).
  factory DavTrust.pinned(CertificatePin pin) = PinnedTrust;

  /// A confirmed `http://` address (R2.6). [origin] is the confirmed
  /// `http://host:port`; requests to any other origin are refused.
  const factory DavTrust.plainHttp(String origin) = PlainHttpTrust;

  /// The rule for [remote]. An `http://` address without a confirmation gets
  /// [SystemTrust], which the request pipeline refuses for `http://` before
  /// it connects (design 5.3).
  static DavTrust forRemote(WebDavRemote remote, WebDavEndpoint endpoint) {
    if (endpoint.isPlainHttp) {
      return remote.plainHttpConfirmed &&
              remote.plainHttpConfirmedFor == endpoint.origin
          ? DavTrust.plainHttp(endpoint.origin)
          : const DavTrust.system();
    }
    final CertificatePin? pin = remote.activePin;
    if (pin != null && pin.origin == endpoint.origin) {
      return DavTrust.pinned(pin);
    }
    return const DavTrust.system();
  }
}

final class SystemTrust extends DavTrust {
  const SystemTrust();
}

final class PinnedTrust extends DavTrust {
  PinnedTrust(this.pin);
  final CertificatePin pin;
}

final class PlainHttpTrust extends DavTrust {
  const PlainHttpTrust(this.origin);

  /// `http://host:port` the user confirmed (see `webDavOrigin`).
  final String origin;
}

String _hex(List<int> bytes) {
  const String digits = '0123456789abcdef';
  final StringBuffer b = StringBuffer();
  for (final int v in bytes) {
    b
      ..write(digits[v >> 4])
      ..write(digits[v & 15]);
  }
  return b.toString();
}

/// The details of [cert]. Runs inside the certificate callback, so it is
/// synchronous and must not throw (spike, design 11.1).
CertificateInfo certificateInfoOf(X509Certificate cert) => CertificateInfo(
  sha256: _hex(const DartSha256().hashSync(cert.der).bytes),
  subject: cert.subject,
  issuer: cert.issuer,
  notBefore: cert.startValidity,
  notAfter: cert.endValidity,
);

/// Makes the client for one remote and installs the certificate callback.
/// For a pin, the callback also compares the connection's host and port with
/// the pin's origin.
///
/// [clientFactory] replaces the system trust store in tests. It is not called
/// for a pinned remote, and the callback is set after it returns, so it cannot
/// turn the rule off (WT1.3). [onRejected] receives every certificate the
/// callback refuses.
HttpClient createDavClient({
  required DavTrust trust,
  HttpClient Function()? clientFactory,
  required void Function(CertificateInfo rejected) onRejected,
}) {
  final HttpClient c = switch (trust) {
    // No roots: no certificate passes validation, so the callback runs on
    // every handshake and decides alone (decision D1).
    PinnedTrust() => HttpClient(
      context: SecurityContext(withTrustedRoots: false),
    ),
    SystemTrust() || PlainHttpTrust() => (clientFactory ?? HttpClient.new)(),
  };
  c.badCertificateCallback = (X509Certificate cert, String h, int p) {
    final CertificateInfo info;
    try {
      info = certificateInfoOf(cert);
    } catch (_) {
      return false;
    }
    // The pin counts only for the host and port it was given for (D4).
    if (trust is PinnedTrust &&
        info.sha256 == trust.pin.sha256 &&
        webDavOrigin('https://${h.contains(':') ? '[$h]' : h}:$p') ==
            trust.pin.origin) {
      return true;
    }
    onRejected(info);
    return false;
  };
  return c;
}
