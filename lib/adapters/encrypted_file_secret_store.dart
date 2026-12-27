/// Passwords in an encrypted file in the app data folder (spec secret-store,
/// design 5). The Linux fallback when no Secret Service is usable (R9.2).
///
/// Files, all mode 0600 in a folder of mode 0700 when this class created it:
/// `secrets.key` (32 random bytes), `secrets.enc` (AES-256-GCM),
/// `secrets.enc.tmp` (the next version), `secrets.enc.unreadable` (an old file
/// that could not be read).
///
/// Protects against other users and against copies of `secrets.enc` taken
/// without `secrets.key`. It does not protect against a program running as the
/// same user, root, or a copy of the whole folder (design 5.4).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../domain/operation_log.dart';
import '../platform/secret_exception.dart';
import '../platform/secret_store.dart';
import 'secure_files.dart';
import 'serial_runner.dart';

const String encFileName = 'secrets.enc';
const String keyFileName = 'secrets.key';
const String unreadableFileName = 'secrets.enc.unreadable';

const List<int> _magic = <int>[0x53, 0x53, 0x45, 0x43]; // "SSEC"
const int _version = 1;
const int _headerLength = 5;
const int _nonceLength = 12;
const int _macLength = 16;
const int _keyLength = 32;

class EncryptedFileSecretStore implements SecretStore {
  EncryptedFileSecretStore(this.dir, {this.log});

  final Directory dir;
  final OperationLog? log;
  final SerialRunner _runner = SerialRunner();
  final AesGcm _aes = AesGcm.with256bits();

  /// Mode-safe file writing in [dir], shared with the keyring index.
  late final SecureFiles files = SecureFiles(dir);

  /// Test hook: runs after the temporary file is created and set to 0600, and
  /// before any content is written to it.
  @visibleForTesting
  set debugAfterChmod(Future<void> Function(File tmp)? v) =>
      files.debugAfterChmod = v;

  /// Test hook: runs after the temporary file is complete, before the rename.
  /// Throwing here simulates a crash.
  @visibleForTesting
  set debugBeforeRename(Future<void> Function(File tmp)? v) =>
      files.debugBeforeRename = v;

  @override
  SecretBackend get backend => SecretBackend.encryptedFile;

  File _file(String name) => File(p.join(dir.path, name));

  /// One operation at a time in this process ([_runner]) and in all processes
  /// ([SecureFiles.locked]). File errors become [SecretStoreFailure] (SS7.2).
  Future<T> _serial<T>(Future<T> Function() job) => _runner.run(
    () => files.locked(() async {
      try {
        return await job();
      } on FileSystemException catch (e) {
        throw SecretStoreFailure(cause: e.runtimeType);
      }
    }),
  );

  @override
  Future<String?> readPassword(String remoteId) =>
      _serial(() async => (await _load())[remoteId]);

  @override
  Future<void> writePassword(String remoteId, String password) =>
      _serial(() async {
        Map<String, String> entries;
        try {
          entries = await _load();
        } on SecretUnreadable {
          await _moveAside();
          entries = <String, String>{};
        }
        entries[remoteId] = password;
        await _save(entries);
      });

  /// An unreadable file cannot be cleaned, so it is set aside: its entries
  /// could otherwise become readable again later (a restored key) and win over
  /// a newer password in the keyring (SS5.6, SS6.4).
  @override
  Future<void> deletePassword(String remoteId) => _serial(() async {
    final Map<String, String> entries;
    try {
      entries = await _load();
    } on SecretUnreadable {
      await _moveAside();
      return;
    }
    if (entries.remove(remoteId) == null) return;
    await _save(entries);
  });

  /// The IDs held in the file. Throws [SecretUnreadable] like a read.
  Future<Set<String>> ids() =>
      _serial(() async => (await _load()).keys.toSet());

  /// True when `secrets.enc` or `secrets.key` exists.
  bool get hasFiles =>
      _file(encFileName).existsSync() || _file(keyFileName).existsSync();

  /// Removes `secrets.enc` and `secrets.key`. Used after the last entry moved
  /// to the keyring. Does nothing when entries are present again (another
  /// process wrote while this one was busy).
  Future<void> deleteFilesIfEmpty() => _serial(() async {
    try {
      if ((await _load()).isNotEmpty) return;
    } on SecretUnreadable {
      return;
    }
    for (final String name in <String>[encFileName, keyFileName]) {
      final File f = _file(name);
      if (f.existsSync()) await f.delete();
    }
  });

  // ---- reading ----

  Future<Map<String, String>> _load() async {
    final File enc = _file(encFileName);
    if (!enc.existsSync()) return <String, String>{};
    await _tighten(enc);
    final File keyFile = _file(keyFileName);
    if (!keyFile.existsSync()) throw const SecretUnreadable();
    await _tighten(keyFile);
    final Uint8List keyBytes;
    final Uint8List data;
    try {
      keyBytes = await keyFile.readAsBytes();
      data = await enc.readAsBytes();
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
    if (keyBytes.length != _keyLength) throw const SecretUnreadable();
    if (data.length < _headerLength + _nonceLength + _macLength) {
      throw const SecretUnreadable();
    }
    for (int i = 0; i < _magic.length; i++) {
      if (data[i] != _magic[i]) throw const SecretUnreadable();
    }
    if (data[4] != _version) throw const SecretUnreadable();
    final Uint8List clear;
    try {
      final SecretBox box = SecretBox(
        data.sublist(_headerLength + _nonceLength, data.length - _macLength),
        nonce: data.sublist(_headerLength, _headerLength + _nonceLength),
        mac: Mac(data.sublist(data.length - _macLength)),
      );
      clear = Uint8List.fromList(
        await _aes.decrypt(
          box,
          secretKey: SecretKeyData(keyBytes),
          aad: data.sublist(0, _headerLength),
        ),
      );
    } on SecretBoxAuthenticationError {
      throw const SecretUnreadable();
    }
    try {
      final Object? json = jsonDecode(utf8.decode(clear));
      final Object? entries = (json as Map<String, Object?>)['entries'];
      return Map<String, String>.from(entries! as Map<Object?, Object?>);
    } on Object {
      throw const SecretUnreadable();
    }
  }

  Future<void> _tighten(File f) => files.tighten(f, log: log);

  // ---- writing ----

  Future<void> _moveAside() async {
    final File enc = _file(encFileName);
    if (enc.existsSync()) {
      await enc.rename(p.join(dir.path, unreadableFileName));
    }
    // A key that did not open the old file is of no use. A new one is made.
    final File key = _file(keyFileName);
    if (key.existsSync()) await key.delete();
    await log?.add(
      LogLevel.warning,
      'secrets.unreadable',
      'The password file could not be read and was set aside',
    );
  }

  Future<void> _save(Map<String, String> entries) async {
    await _ensureDir();
    final File keyFile = _file(keyFileName);
    Uint8List keyBytes = Uint8List(0);
    if (keyFile.existsSync()) {
      await _tighten(keyFile);
      keyBytes = await keyFile.readAsBytes();
    }
    // _load already checked the key whenever secrets.enc exists, so a bad key
    // here belongs to no file and is replaced.
    if (keyBytes.length != _keyLength) {
      keyBytes = Uint8List.fromList(
        (await SecretKeyData.random(length: _keyLength).extractBytes()),
      );
      await _writeAtomic(keyFileName, keyBytes);
    }
    final List<int> nonce = _aes.newNonce();
    final Uint8List header = Uint8List.fromList(<int>[..._magic, _version]);
    final SecretBox box = await _aes.encrypt(
      utf8.encode(jsonEncode(<String, Object?>{'entries': entries})),
      secretKey: SecretKeyData(keyBytes),
      nonce: nonce,
      aad: header,
    );
    final Uint8List out = Uint8List.fromList(<int>[
      ...header,
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
    await _writeAtomic(encFileName, out);
  }

  Future<void> _ensureDir() => files.ensureDir();

  Future<void> _writeAtomic(String name, Uint8List bytes) =>
      files.writeAtomic(name, bytes);
}
