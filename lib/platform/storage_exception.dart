/// Errors shared by [RemoteStorage] and [FolderAccess] (R10.4).
///
/// Implementations must put only a plain-language [message] in these. No URLs
/// with user info, no headers, no passwords (R9.3). [cause] is for debugging;
/// it is not shown or logged by default.
library;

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

/// The caller cancelled through a CancelToken.
final class StorageCancelled extends StorageException {
  const StorageCancelled([super.message = 'Cancelled.']);
}

/// Anything else.
final class StorageOtherError extends StorageException {
  const StorageOtherError(super.message, {super.cause});
}
