/// Linux password storage: the Secret Service when it is usable, the
/// encrypted file when it is not, and the moves between them (spec
/// secret-store, design 6).
///
/// Rules, in short (the table with every row is design 6.4):
/// - A write goes to the keyring when it is `available`, else to the file.
/// - A read checks the file first. A password in the file is always newer than
///   one in the keyring, because a keyring write removes the file entry.
/// - Entries in the file move to the keyring when it becomes `available`.
/// - Nothing is ever copied from the keyring into the file.
library;

import 'dart:io';

import '../domain/operation_log.dart';
import '../platform/secret_exception.dart';
import '../platform/secret_store.dart';
import 'encrypted_file_secret_store.dart';
import 'secret_index.dart';
import 'secret_service_store.dart';
import 'serial_runner.dart';

class LinuxSecretStore implements SecretStore {
  /// [keyring] and [file] exist for tests.
  LinuxSecretStore(
    Directory dir, {
    this.log,
    SecretServiceStore? keyring,
    EncryptedFileSecretStore? file,
  }) : keyring = keyring ?? SecretServiceStore(),
       file = file ?? EncryptedFileSecretStore(dir, log: log) {
    _index = SecretIndex(this.file.files);
  }

  final OperationLog? log;
  final SecretServiceStore keyring;
  final EncryptedFileSecretStore file;
  late final SecretIndex _index;
  final SerialRunner _runner = SerialRunner();

  SecretBackend _backend = SecretBackend.encryptedFile;

  @override
  SecretBackend get backend => _backend;

  /// One state check without a prompt, and the move of file entries when the
  /// keyring is usable. Call before `runApp` (SS1.4). Never throws.
  Future<void> initialize() => _serial(() async {
    try {
      await _apply(await keyring.check(allowPrompt: false), allowPrompt: false);
    } on Object {
      // A failing check leaves the file backend in place.
    }
  });

  /// One operation at a time in this process and, through the lock file, in
  /// all processes: the Linux runner allows several app instances, and they
  /// share the files and the index.
  Future<T> _serial<T>(Future<T> Function() job) =>
      _runner.run(() => file.files.locked(job));

  /// Allows one more unlock prompt, then checks again (SS6.9).
  Future<void> retryUnlock() => _serial(() async {
    await _apply(await keyring.retryUnlock());
  });

  // ---- operations ----

  @override
  Future<void> writePassword(String remoteId, String password) =>
      _serial(() async {
        final SecretServiceState state = await _enter();
        if (state == SecretServiceState.available) {
          try {
            await keyring.writePassword(remoteId, password);
            if (await keyring.readPassword(remoteId) != password) {
              throw const SecretStoreFailure();
            }
            await _index.add(remoteId);
          } on SecretStoreException {
            // W2: the keyring failed this write. The file takes it.
            _setBackend(SecretBackend.encryptedFile);
            await file.writePassword(remoteId, password);
            return;
          }
          // The file entry must go, or it would win the next read (SS6.2).
          try {
            await file.deletePassword(remoteId);
          } on SecretStoreException {
            throw const SecretStoreFailure();
          }
          return;
        }
        await file.writePassword(remoteId, password);
      });

  @override
  Future<String?> readPassword(String remoteId) => _serial(() async {
    final SecretServiceState state = await _enter();
    try {
      final String? v = await file.readPassword(remoteId);
      if (v != null) return v;
    } on SecretUnreadable {
      // The file may hold a newer password than the keyring (SS6.4), and it
      // cannot be read. Say so instead of returning a possibly stale one. The
      // next write or delete for any ID sets the file aside, and reads work
      // again.
      rethrow;
    }
    if (state == SecretServiceState.available) {
      // A delete that could not reach the keyring and still has not.
      if ((await _index.readPendingDeletes()).contains(remoteId)) return null;
      return keyring.readPassword(remoteId);
    }
    if ((await _index.read()).contains(remoteId)) {
      throw state == SecretServiceState.locked
          ? const SecretStoreLocked()
          : const SecretStoreUnavailable();
    }
    return null;
  });

  @override
  Future<void> deletePassword(String remoteId) => _serial(() async {
    final SecretServiceState state = await _enter();
    bool keyringDone = false;
    if (state == SecretServiceState.available) {
      try {
        await keyring.deletePassword(remoteId);
        keyringDone = true;
      } on SecretStoreLocked {
        // The keyring locked in between. Handled as "cannot reach" below.
      } on SecretStoreUnavailable {
        // Same.
      }
    }
    await file.deletePassword(remoteId);
    if (keyringDone) {
      await _index.remove(remoteId);
    } else {
      // The keyring item, if any, is removed at the next usable check (SS6.8).
      await _index.markPendingDelete(remoteId);
    }
  });

  // ---- state and moves ----

  Future<SecretServiceState> _enter() async {
    final SecretServiceState s = await keyring.check();
    await _apply(s);
    return s;
  }

  Future<void> _apply(
    SecretServiceState state, {
    bool allowPrompt = true,
  }) async {
    _setBackend(
      state == SecretServiceState.available
          ? SecretBackend.libsecret
          : SecretBackend.encryptedFile,
    );
    if (state == SecretServiceState.available) {
      await _move(allowPrompt: allowPrompt);
    }
  }

  void _setBackend(SecretBackend b) {
    if (b == _backend) return;
    _backend = b;
    log?.add(
      LogLevel.info,
      'secrets.backend_changed',
      'Password backend changed',
      fields: <String, String>{'backend': b.name},
    );
  }

  /// Finishes deletes that could not reach the keyring (design 6.4, D3).
  Future<void> _finishPendingDeletes({required bool allowPrompt}) async {
    for (final String id in await _index.readPendingDeletes()) {
      try {
        await keyring.deletePassword(id, allowPrompt: allowPrompt);
        await _index.remove(id);
      } on SecretStoreLocked {
        _setBackend(SecretBackend.encryptedFile);
        return;
      } on SecretStoreUnavailable {
        _setBackend(SecretBackend.encryptedFile);
        return;
      } on SecretStoreException {
        return; // Try again at the next check.
      }
    }
  }

  /// M1 to M3: moves file entries into the keyring, one by one.
  Future<void> _move({required bool allowPrompt}) async {
    await _finishPendingDeletes(allowPrompt: allowPrompt);
    if (!file.hasFiles) return;
    final Set<String> ids;
    try {
      ids = await file.ids();
    } on SecretStoreException {
      return; // Unreadable or failing: leave it for a later write to deal with.
    }
    int moved = 0;
    for (final String id in ids) {
      try {
        final String? pw = await file.readPassword(id);
        if (pw == null) continue;
        await keyring.writePassword(id, pw, allowPrompt: allowPrompt);
        if (await keyring.readPassword(id, allowPrompt: allowPrompt) != pw) {
          continue;
        }
        await _index.add(id);
        await file.deletePassword(id);
        moved++;
      } on SecretStoreLocked {
        _setBackend(SecretBackend.encryptedFile);
        break;
      } on SecretStoreUnavailable {
        _setBackend(SecretBackend.encryptedFile);
        break;
      } on SecretStoreException {
        continue; // M2: stays in the file, retried at the next check.
      }
    }
    if (moved > 0) {
      await log?.add(
        LogLevel.info,
        'secrets.moved',
        'Moved passwords to the system keyring',
        fields: <String, String>{'count': '$moved'},
      );
    }
    try {
      await file.deleteFilesIfEmpty();
    } on SecretStoreException {
      // Leave the files.
    }
  }
}
