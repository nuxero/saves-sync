/// Maps HTTP statuses and `dart:io` failures to the [StorageException]
/// family (spec `webdav-remote`, design 7.1).
///
/// Every message is fixed text. None holds a URL, a user name, a header or a
/// response body. The host appears only in the "could not reach" message,
/// because the user needs it to check the address (WD10.1).
library;

import 'dart:async';
import 'dart:io';

import '../platform/storage_exception.dart';

const String _noSpace =
    'The server has no space left, or the file is too big for it. '
    'Free space on the server, or ask its owner to raise the upload limit.';
const String _notDav =
    'The server does not support WebDAV at this address. '
    'Check the URL of the remote.';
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
