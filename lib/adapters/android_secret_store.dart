/// Passwords on Android: AES-GCM with a key in the Android Keystore, through a
/// platform channel written in this repository (spec secret-store, design 8).
library;

import 'package:flutter/services.dart';

import '../platform/secret_exception.dart';
import '../platform/secret_store.dart';
import 'serial_runner.dart';

const String secretsChannelName = 'dev.hectorzelaya.save_sync/secrets';

class AndroidSecretStore implements SecretStore {
  AndroidSecretStore({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(secretsChannelName);

  final MethodChannel _channel;
  final SerialRunner _runner = SerialRunner();

  @override
  SecretBackend get backend => SecretBackend.keystore;

  @override
  Future<String?> readPassword(String remoteId) =>
      _call<String>('read', <String, Object?>{'id': remoteId});

  @override
  Future<void> writePassword(String remoteId, String password) => _call<void>(
    'write',
    <String, Object?>{'id': remoteId, 'password': password},
  );

  @override
  Future<void> deletePassword(String remoteId) =>
      _call<void>('delete', <String, Object?>{'id': remoteId});

  /// Maps channel errors to fixed-text exceptions. The platform's own message
  /// and details are dropped: they are not ours to trust with a password or an
  /// ID (SS7.2).
  Future<T?> _call<T>(String method, Map<String, Object?> args) =>
      _runner.run<T?>(() async {
        try {
          return await _channel.invokeMethod<T>(method, args);
        } on PlatformException catch (e) {
          if (e.code == 'unreadable') throw const SecretUnreadable();
          throw SecretStoreFailure(cause: e.code);
        } on MissingPluginException {
          throw const SecretStoreFailure(cause: 'MissingPluginException');
        }
      });
}
