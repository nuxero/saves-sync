/// Secret storage contract for WebDAV passwords (R9.1, R9.2).
///
/// Implemented in spec `secret-store` (`lib/adapters/`). Passwords are keyed
/// by remote ID, so renaming a remote keeps its password. Deleting a remote
/// must call [SecretStore.deletePassword]. Failures other than "nothing
/// stored" are thrown as `SecretStoreException` (see `secret_exception.dart`).
library;

enum SecretBackend {
  /// Android Keystore.
  keystore,

  /// Linux Secret Service.
  libsecret,

  /// Encrypted file in the config folder, mode 0600. The UI must tell the user
  /// when this is in use (R9.2).
  encryptedFile,
}

abstract interface class SecretStore {
  /// The backend the next write goes to. On Linux it can change between calls
  /// (the keyring appears or goes away), so read it after the operation that
  /// matters, not once at start-up.
  SecretBackend get backend;

  /// Null means no password is stored for [remoteId].
  Future<String?> readPassword(String remoteId);
  Future<void> writePassword(String remoteId, String password);

  /// Does nothing when no password is stored.
  Future<void> deletePassword(String remoteId);
}
