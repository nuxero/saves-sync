/// Writing small private files in the app data folder (spec secret-store,
/// design 5.3): mode 0600 is set before any content is written, and a file is
/// replaced by rename, so a crash leaves the old file or the new one.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/operation_log.dart';
import '../platform/secret_exception.dart';

/// 0600 as a mode value.
const int mode600 = 384;

const String lockFileName = 'secrets.lock';

int _nextTmp = DateTime.now().microsecondsSinceEpoch;

class SecureFiles {
  SecureFiles(this.dir);

  final Directory dir;

  Future<void> Function(File tmp)? debugAfterChmod;

  Future<void> Function(File tmp)? debugBeforeRename;

  File file(String name) => File(p.join(dir.path, name));

  /// Runs [job] holding an exclusive lock on `secrets.lock`, so that two app
  /// processes (the Linux runner allows several) never change the secret files
  /// at the same time. Reentrant for the same [SecureFiles] inside [job], so
  /// callers can nest. Maps file errors to [SecretStoreFailure].
  Future<T> locked<T>(Future<T> Function() job) async {
    if (Zone.current[this] == true) return job();
    final RandomAccessFile raf;
    try {
      await ensureDir();
      final File f = file(lockFileName);
      if (!f.existsSync()) {
        await f.create();
        await _chmod(f, '600');
      }
      raf = await f.open(mode: FileMode.append);
      try {
        await raf.lock(FileLock.blockingExclusive);
      } catch (_) {
        await raf.close();
        rethrow;
      }
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
    try {
      return await runZoned(job, zoneValues: <Object?, Object?>{this: true});
    } finally {
      try {
        await raf.unlock();
      } catch (_) {
        // Closing the file releases the lock anyway.
      }
      await raf.close();
    }
  }

  /// Creates the folder with mode 0700 when it does not exist.
  Future<void> ensureDir() async {
    if (dir.existsSync()) return;
    try {
      await dir.create(recursive: true);
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
    await _chmod(dir, '700');
  }

  /// Tightens a file with a mode wider than 0600 and logs it (SS5.5).
  Future<void> tighten(File f, {OperationLog? log}) async {
    final int mode;
    try {
      mode = f.statSync().mode & 511;
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
    if (mode & ~mode600 == 0) return;
    await _chmod(f, '600');
    await log?.add(
      LogLevel.warning,
      'secrets.permissions_fixed',
      'Tightened permissions of a secret file',
      fields: <String, String>{'file': p.basename(f.path)},
    );
  }

  /// Creates a unique `<name>.<pid>-<n>.tmp`, sets 0600, writes, flushes, then renames over
  /// [name]. A file with content never has a wider mode.
  Future<void> writeAtomic(String name, Uint8List bytes) =>
      locked(() => _writeAtomic(name, bytes));

  Future<void> _writeAtomic(String name, Uint8List bytes) async {
    await ensureDir();
    // The lock makes any other `<name>.*.tmp` a leftover of a crash. The name is
    // unique anyway, so that two writers that somehow overlap never share one.
    final File tmp = file('$name.$pid-${_nextTmp++}.tmp');
    try {
      for (final FileSystemEntity e in dir.listSync()) {
        final String base = p.basename(e.path);
        if (e is File && base.startsWith('$name.') && base.endsWith('.tmp')) {
          await e.delete();
        }
      }
      await tmp.create(exclusive: true);
      await _chmod(tmp, '600');
      await debugAfterChmod?.call(tmp);
      final RandomAccessFile raf = await tmp.open(mode: FileMode.write);
      try {
        await raf.writeFrom(bytes);
        await raf.flush();
      } finally {
        await raf.close();
      }
      await debugBeforeRename?.call(tmp);
      await tmp.rename(p.join(dir.path, name));
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
  }

  Future<void> _chmod(FileSystemEntity f, String mode) async {
    try {
      final ProcessResult r = await Process.run('chmod', <String>[
        mode,
        f.path,
      ]);
      if (r.exitCode != 0) throw const SecretStoreFailure();
      final int actual = f.statSync().mode & 511;
      if (actual != int.parse(mode, radix: 8)) throw const SecretStoreFailure();
    } on ProcessException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    } on FileSystemException catch (e) {
      throw SecretStoreFailure(cause: e.runtimeType);
    }
  }
}
