/// Maps HTTP statuses and `dart:io` failures to the [StorageException]
/// family (spec `webdav-remote`, design 7.1).
///
/// Every message is fixed text. None holds a URL, a user name, a header or a
/// response body. The host appears only in the "could not reach" message,
/// because the user needs it to check the address (WD10.1).
library;

import 'dart:async';
import 'dart:io';

import '../domain/models/certificate.dart';
import '../platform/storage_exception.dart';

const String _noSpace =
    'The server has no space left, or the file is too big for it. '
    'Free space on the server, or ask its owner to raise the upload limit.';
const String _notDav =
    'The server does not support WebDAV at this address. '
    'Check the URL of the remote.';

/// The server refused a file or folder name (WC3.11).
const String nameRefusedMessage =
    'The server does not accept this file or folder name. '
    "Rename it, or check the server's rules for names.";
const String _busy =
    'The server is busy or had a problem. Try again in a moment.';

/// Statuses that mean "try again" (WD10.3).
const Set<int> transientStatuses = <int>{408, 425, 429, 500, 502, 503, 504};

/// Turns a status that the operation did not accept into an exception.
///
/// [method] is the HTTP method. [isRoot] is true when the request was for the
/// base path itself.
StorageException mapStatus(int status, String method, {required bool isRoot}) {
  if (status == 401) {
    return const StorageAuthFailed(
      "The server did not accept the user name or password. "
      "Check them in the remote's settings.",
      reason: AuthFailedReason.credentials,
    );
  }
  if (status == 403) {
    return const StorageAuthFailed(
      'This account is not allowed to do that on the server. '
      'Check its permissions and the base path.',
      reason: AuthFailedReason.forbidden,
    );
  }
  if (status == 404) {
    return StorageNotFound(
      isRoot
          ? 'The base path was not found on the server. '
                'Check the base path of the remote.'
          : 'Not found on the server.',
    );
  }
  if (status == 405) {
    return method == 'MKCOL'
        ? const StorageAlreadyExists('A folder with this name already exists.')
        : const StorageOtherError(_notDav);
  }
  if (status == 409 &&
      (method == 'MKCOL' || method == 'PUT' || method == 'MOVE')) {
    return const StorageNotFound(
      'The folder to put this in does not exist on the server.',
    );
  }
  // Our PUT, MKCOL and MOVE requests are well formed, so a 400 to them is
  // about the name: Nextcloud refuses `*.part` and other forbidden names
  // this way (spec webdav-compat, WC3.11).
  if (status == 400 &&
      (method == 'PUT' || method == 'MKCOL' || method == 'MOVE')) {
    return const StorageOtherError(nameRefusedMessage);
  }
  if (status == 412 && method == 'MOVE') {
    return const StorageAlreadyExists(
      'Something with this name already exists.',
    );
  }
  if (status == 413 || status == 507) {
    return const StorageOtherError(_noSpace);
  }
  if (status == 423) {
    return const StorageOtherError(
      'The file is locked on the server. Try again later.',
    );
  }
  if (status == 301 || status == 302 || status == 307 || status == 308) {
    return const StorageOtherError(
      'The server moved this address. Check the URL of the remote.',
    );
  }
  if (status == 501) {
    return const StorageOtherError(_notDav);
  }
  if (transientStatuses.contains(status)) {
    return const StorageNetworkError(_busy);
  }
  if (status >= 200 && status < 300) {
    return const StorageOtherError(
      'The address does not look like a WebDAV server. '
      'Check the URL of the remote.',
    );
  }
  return StorageOtherError('The server refused the request (HTTP $status).');
}

bool _mentionsCertificate(Object e) {
  final String t = e.toString().toLowerCase();
  if (t.contains('certificate') || t.contains('hostname mismatch')) return true;
  return false;
}

/// Maps a failure from `dart:io` or a timeout. [host] is only for the
/// "could not reach" message. [cause] keeps the original for debugging.
/// The `cause` of a transport failure: only the type of the `dart:io`
/// exception. Its text can hold the request URI, and so the user name when
/// the address path contains it (WD4.5).
final class TransportCause {
  const TransportCause(this.type);
  final String type;

  @override
  String toString() => type;
}

StorageException mapTransportError(Object e, {required String host}) {
  if (e is StorageException) return e;
  final TransportCause cause = TransportCause(e.runtimeType.toString());
  if (e is CertificateException ||
      (e is HandshakeException && _mentionsCertificate(e))) {
    return StorageOtherError(
      "The server's certificate is not trusted, has expired or does not "
      'match the address. Check the URL of the remote.',
      cause: cause,
    );
  }
  if (e is SocketException) {
    return StorageNetworkError(
      'Could not reach the server $host. Check your Wi-Fi and the address.',
      cause: cause,
    );
  }
  if (e is TimeoutException) {
    return StorageNetworkError(
      'The server did not answer in time. Check your connection and try again.',
      cause: cause,
    );
  }
  if (e is HandshakeException || e is TlsException || e is HttpException) {
    return StorageNetworkError(
      'The connection to the server broke. Try again.',
      cause: cause,
    );
  }
  return StorageOtherError(
    'The server gave an unexpected answer.',
    cause: cause,
  );
}

// ---- spec webdav-tls --------------------------------------------------------

const String plainHttpNotConfirmedMessage =
    'This remote uses http://, so the password and saves would travel '
    'unencrypted. Open the remote and confirm, or change the address to '
    'https://.';
const String certificateUntrustedMessage =
    "This device does not trust the server's certificate. Open the remote to "
    "check the certificate, and trust it only if it is your server's.";
const String certificateChangedMessage =
    "The server's certificate changed since you trusted it. Open the remote "
    'and compare the new certificate before you trust it.';
const String httpsOnlyMessage =
    'The server only accepts https://. Change the address of the remote to '
    'https://.';

/// The error for a request to an `http://` address without a confirmation.
const StorageTrustRequired plainHttpNotConfirmed = StorageTrustRequired(
  plainHttpNotConfirmedMessage,
  problem: TrustProblem.plainHttpNotConfirmed,
);

/// The error for a handshake that the certificate callback refused. [pinned]
/// is the saved pin, or null when the remote uses system trust.
StorageTrustRequired certificateRejected(
  CertificateInfo presented,
  CertificatePin? pinned,
) => pinned == null
    ? StorageTrustRequired(
        certificateUntrustedMessage,
        problem: TrustProblem.certificateUntrusted,
        presented: presented,
      )
    : StorageTrustRequired(
        certificateChangedMessage,
        problem: TrustProblem.certificateChanged,
        presented: presented,
        pinned: pinned,
      );

/// The `HandshakeException` that follows a `false` from the certificate
/// callback names `CERTIFICATE_VERIFY_FAILED` (spike, design 11.1 e).
bool isCertificateVerifyFailure(Object e) =>
    e is HandshakeException && _mentionsCertificate(e);
