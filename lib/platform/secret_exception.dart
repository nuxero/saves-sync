/// Errors from [SecretStore] (spec `secret-store`, design 3).
///
/// The [message] is fixed text that names the action the user can take. It
/// never contains a password, a remote ID, a file path or a D-Bus path
/// (R9.3). [cause] is for debugging; it is not shown or logged.
library;

sealed class SecretStoreException implements Exception {
  final String message;
  final Object? cause;
  const SecretStoreException(this.message, {this.cause});

  @override
  String toString() => '$runtimeType: $message';
}

/// The password is in the system keyring and the keyring is locked.
final class SecretStoreLocked extends SecretStoreException {
  const SecretStoreLocked({super.cause})
    : super(
        'The password is in your system keyring, which is locked. '
        'Unlock it, or enter the password again.',
      );
}

/// The password is in the system keyring and the keyring is not running.
final class SecretStoreUnavailable extends SecretStoreException {
  const SecretStoreUnavailable({super.cause})
    : super(
        'The password is in your system keyring, which is not running now. '
        'Start it, or enter the password again.',
      );
}

/// A stored entry or file cannot be decrypted any more.
final class SecretUnreadable extends SecretStoreException {
  const SecretUnreadable({super.cause})
    : super("The saved password can't be read any more. Enter it again.");
}

/// Anything else: an I/O error or a bus error.
final class SecretStoreFailure extends SecretStoreException {
  const SecretStoreFailure({super.cause})
    : super('Could not save or read the password. Try again.');
}
