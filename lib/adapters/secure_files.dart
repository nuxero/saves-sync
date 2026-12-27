/// Writing small private files in the app data folder (spec secret-store,
/// design 5.3): mode 0600 is set before any content is written, and a file is
/// replaced by rename, so a crash leaves the old file or the new one.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/operation_log.dart';
import '../platform/secret_exception.dart';

/// 0600 as a mode value.
const int mode600 = 384;

class SecureFiles {
  SecureFiles(this.dir);

  final Directory dir;

  Future<void> Function(File tmp)? debugAfterChmod;

  Future<void> Function(File tmp)? debugBeforeRename;

  File file(String name) => File(p.join(dir.path, name));

  /// Creates the folder with mode 0700 when it does not exist.
  Future<void> ensureDir() async {
    if (dir.existsSync()) return;
    await dir.create(recursive: true);
    await _chmod(dir, '700');
  }

  /// Tightens a file with a mode wider than 0600 and logs it (SS5.5).
  Future<void> tighten(File f, {OperationLog? log}) async {
    final int mode = f.statSync().mode & 511;
    if (mode & ~mode600 == 0) return;
    await _chmod(f, '600');
    await log?.add(
      LogLevel.warning,
      'secrets.permissions_fixed',
      'Tightened permissions of a secret file',
      fields: <String, String>{'file': p.basename(f.path)},
    );
  }

  /// Creates `<name>.tmp`, sets 0600, writes, flushes, then renames over
  /// [name]. A file with content never has a wider mode.
  Future<void> writeAtomic(String name, Uint8List bytes) async {
    await ensureDir();
    final File tmp = file('$name.tmp');
    try {
      if (tmp.existsSync()) await tmp.delete();
      await tmp.create();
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
    final ProcessResult r = await Process.run('chmod', <String>[mode, f.path]);
    if (r.exitCode != 0) throw const SecretStoreFailure();
    final int actual = f.statSync().mode & 511;
    if (actual != int.parse(mode, radix: 8)) throw const SecretStoreFailure();
  }
}
