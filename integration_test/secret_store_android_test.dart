// Runs the shared SecretStore contract on an Android emulator or device,
// through the real platform channel, the Kotlin code and the real Android
// Keystore. Run with:
//
//   flutter test integration_test/secret_store_android_test.dart -d <device>
//
// Deleting the Keystore key and recovering is covered by
// `android/app/src/androidTest/.../KeystoreAeadTest.kt`, because the channel
// has no call to delete the key (it should not have one).
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:save_sync/adapters/android_secret_store.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../test/fakes/secret_store_contract.dart';

/// Gives each test its own IDs, because the real store keeps its data between
/// tests (and between runs).
class _Prefixed implements SecretStore {
  _Prefixed(this._inner, this._prefix);
  final SecretStore _inner;
  final String _prefix;

  @override
  SecretBackend get backend => _inner.backend;
  @override
  Future<String?> readPassword(String id) => _inner.readPassword('$_prefix$id');
  @override
  Future<void> writePassword(String id, String pw) =>
      _inner.writePassword('$_prefix$id', pw);
  @override
  Future<void> deletePassword(String id) =>
      _inner.deletePassword('$_prefix$id');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  String prefix = '';
  secretStoreContract('AndroidSecretStore on the real Keystore', () async {
    prefix = 'it-${Random.secure().nextInt(1 << 30).toRadixString(16)}-';
    return _Prefixed(AndroidSecretStore(), prefix);
  }, reopen: () async => _Prefixed(AndroidSecretStore(), prefix));

  test('backend is keystore', () {
    expect(AndroidSecretStore().backend, SecretBackend.keystore);
  });
}
