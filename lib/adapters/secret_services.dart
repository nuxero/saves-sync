/// Chooses the password store for the running OS (spec secret-store, design 9).
library;

import 'dart:io';

import '../domain/operation_log.dart';
import '../platform/secret_store.dart';
import 'android_secret_store.dart';
import 'linux_secret_store.dart';

/// [dir] is the app data folder. On Linux this finishes its first backend
/// check (no unlock prompt, at most a few seconds) before it returns, so
/// `backend` is right on the first frame (SS1.4).
Future<SecretStore> createSecretStore(Directory dir, OperationLog log) async {
  if (Platform.isAndroid) return AndroidSecretStore();
  final LinuxSecretStore store = LinuxSecretStore(dir, log: log);
  await store.initialize();
  return store;
}
