/// Secret storage contract for WebDAV passwords (R9.1, R9.2).
///
/// Implemented in spec `webdav-remote`. Passwords are keyed by remote ID, so
/// renaming a remote keeps its password. Deleting a remote must call
/// [SecretStore.deletePassword].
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
  SecretBackend get backend;

  Future<String?> readPassword(String remoteId);
  Future<void> writePassword(String remoteId, String password);

  /// Does nothing when no password is stored.
  Future<void> deletePassword(String remoteId);
}
