import 'package:save_sync/platform/secret_store.dart';

class FakeSecretStore implements SecretStore {
  final Map<String, String> _data = <String, String>{};

  @override
  SecretBackend backend = SecretBackend.encryptedFile;

  @override
  Future<String?> readPassword(String remoteId) async => _data[remoteId];

  @override
  Future<void> writePassword(String remoteId, String password) async =>
      _data[remoteId] = password;

  @override
  Future<void> deletePassword(String remoteId) async => _data.remove(remoteId);
}
