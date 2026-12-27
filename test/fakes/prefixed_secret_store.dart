import 'package:save_sync/platform/secret_store.dart';

/// Gives a test its own IDs on a store that keeps data between tests, and
/// remembers them so the test can clean up.
class PrefixedSecretStore implements SecretStore {
  PrefixedSecretStore(this.inner, this.prefix, [Set<String>? touched])
    : touched = touched ?? <String>{};

  final SecretStore inner;
  final String prefix;

  /// Full IDs (with prefix) written through this wrapper or its reopened twin.
  final Set<String> touched;

  PrefixedSecretStore withInner(SecretStore other) =>
      PrefixedSecretStore(other, prefix, touched);

  @override
  SecretBackend get backend => inner.backend;

  @override
  Future<String?> readPassword(String id) => inner.readPassword('$prefix$id');

  @override
  Future<void> writePassword(String id, String pw) {
    touched.add('$prefix$id');
    return inner.writePassword('$prefix$id', pw);
  }

  @override
  Future<void> deletePassword(String id) => inner.deletePassword('$prefix$id');

  /// Removes everything this wrapper wrote.
  Future<void> cleanUp() async {
    for (final String id in touched) {
      await inner.deletePassword(id);
    }
  }
}
