/// Errors shared by [RemoteStorage] and [FolderAccess] (R10.4).
///
/// Implementations must put only a plain-language [message] in these. No URLs
/// with user info, no headers, no passwords (R9.3). [cause] is for debugging;
/// it is not shown or logged by default.
library;

import '../domain/models/certificate.dart';

/// The subclasses are [StorageNotFound], [StorageAlreadyExists],
/// [StorageAccessLost], [StorageAuthFailed], [StorageNetworkError],
/// [StorageTrustRequired], [StorageCancelled] and [StorageOtherError].
sealed class StorageException implements Exception {
  /// Plain language, with the action the user can take where there is one.
  final String message;
  final Object? cause;
  const StorageException(this.message, {this.cause});

  @override
  String toString() => '$runtimeType: $message';
}

/// The file or folder does not exist.
final class StorageNotFound extends StorageException {
  const StorageNotFound(super.message, {super.cause});
}

/// The destination already exists. Never overwritten by rename or createFolder.
final class StorageAlreadyExists extends StorageException {
  const StorageAlreadyExists(super.message, {super.cause});
}

/// Why access to a folder is gone.
enum AccessLostReason {
  /// The grant is gone or was never given. The user must pick the folder again.
  permission,

  /// The folder or its drive is missing. Connecting the drive may be enough.
  unavailable,

  /// The app cannot tell.
  unknown,
}

/// The app lost access to the folder. The user must pick it again (R3.7).
final class StorageAccessLost extends StorageException {
  final AccessLostReason reason;
  const StorageAccessLost(
    super.message, {
    this.reason = AccessLostReason.unknown,
    super.cause,
  });
}

/// Why the server or the app refused to authenticate.
enum AuthFailedReason {
  /// HTTP 401: the user name or password is wrong.
  credentials,

  /// HTTP 403: the account may not do this.
  forbidden,

  /// No password is saved, or the secret store could not give it. No request
  /// was sent.
  passwordUnavailable,
}

/// Authentication or permission failed. [reason] says which, because each
/// needs a different action from the user.
final class StorageAuthFailed extends StorageException {
  final AuthFailedReason reason;
  const StorageAuthFailed(
    super.message, {
    this.reason = AuthFailedReason.credentials,
    super.cause,
  });
}

/// A network failure. The only error the sync engine retries (R10.3).
final class StorageNetworkError extends StorageException {
  const StorageNetworkError(super.message, {super.cause});
}

/// Which trust decision the user must make (spec `webdav-tls`).
enum TrustProblem {
  /// The remote's address is `http://` and the user has not confirmed it for
  /// this origin. Nothing was sent (R2.6).
  plainHttpNotConfirmed,

  /// The system does not trust the server's certificate and the remote has no
  /// pinned one. [StorageTrustRequired.presented] is the certificate (R2.8).
  certificateUntrusted,

  /// The remote has a pinned certificate and the server showed another one.
  /// [StorageTrustRequired.presented] and [StorageTrustRequired.pinned] are
  /// both set (R2.8).
  certificateChanged,
}

/// The user must decide whether to trust this server: confirm `http://`, or
/// check and trust a certificate. Never retried: asking again cannot change
/// the answer.
///
/// The certificate details are only in fields, never in [message] or
/// [toString], because a subject often names a host (R9.3).
final class StorageTrustRequired extends StorageException {
  final TrustProblem problem;

  /// The certificate the server showed, for the two certificate problems.
  final CertificateInfo? presented;

  /// The saved pin, for [TrustProblem.certificateChanged].
  final CertificatePin? pinned;

  const StorageTrustRequired(
    super.message, {
    required this.problem,
    this.presented,
    this.pinned,
    super.cause,
  });
}

/// The caller cancelled through a CancelToken.
final class StorageCancelled extends StorageException {
  const StorageCancelled([super.message = 'Cancelled.']);
}

/// Anything else.
final class StorageOtherError extends StorageException {
  const StorageOtherError(super.message, {super.cause});
}
