import 'dart:convert';
import 'dart:io';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import '../domain/models/json_helpers.dart';
import '../domain/operation_log.dart';
import 'async_queue.dart';
import 'config_migrations.dart';

/// Migration from schema version N to N+1, working on the decoded document.
typedef ConfigMigration = Map<String, Object?> Function(Map<String, Object?>);

/// Stores [AppConfig] in `config.json` inside [directory].
///
/// Writes go to `config.json.tmp` and are renamed over the real file, so a
/// crash leaves the old or the new file, never a partial one. All operations
/// run one at a time.
class JsonConfigRepository implements ConfigRepository {
  /// 2: `webdav-tls` added the trust fields of WebDAV remotes.
  static const int currentSchemaVersion = 3;
  static const String fileName = 'config.json';

  final Directory directory;
  final OperationLog? log;
  final int schemaVersion;

  /// Keyed by the version they migrate from. Defaults to [configMigrations].
  final Map<int, ConfigMigration> migrations;
  final DateTime Function() _now;
  final Future<void> Function(File from, String to) _rename;
  final AsyncQueue _queue = AsyncQueue();
  static int _tmpCounter = 0;

  JsonConfigRepository(
    this.directory, {
    this.log,
    this.schemaVersion = currentSchemaVersion,
    this.migrations = configMigrations,
    DateTime Function()? now,
    Future<void> Function(File from, String to)? renameFile,
  }) : _now = now ?? DateTime.now,
       _rename = renameFile ?? ((File f, String to) async => f.rename(to));

  File get _file => File('${directory.path}/$fileName');

  /// A unique name per write, so two processes (the Linux runner allows
  /// several app instances) never share a temporary file.
  File get _tmp =>
      File('${directory.path}/$fileName.$pid.${_tmpCounter++}.tmp');

  @override
  Future<AppConfig> load() => _queue.run(_load);

  @override
  Future<void> save(AppConfig config) => _queue.run(() => _write(config));

  @override
  Future<AppConfig> update(AppConfig Function(AppConfig current) change) =>
      _queue.run(() async {
        final AppConfig next = change(await _load());
        await _write(next);
        return next;
      });

  Future<AppConfig> _load() async {
    final File file = _file;
    if (!await file.exists()) return AppConfig.empty;

    Map<String, Object?> doc;
    int version;
    final String text;
    try {
      text = await file.readAsString();
      final Object? decoded = jsonDecode(text);
      doc = asObject(decoded, 'config');
      final Object? v = doc['schemaVersion'];
      if (v is! int || v < 1) {
        throw const FormatException('schemaVersion missing or invalid');
      }
      version = v;
    } on FormatException catch (e) {
      return _recoverCorrupt(e.message);
    } on FileSystemException catch (e) {
      return _recoverCorrupt('cannot read file: ${e.message}');
    }

    if (version > schemaVersion) {
      throw ConfigTooNewException(version, schemaVersion);
    }

    if (version < schemaVersion) {
      // From the text that was read, not a copy of the file: another instance
      // may have written a newer version since (webdav-tls review).
      await File('${directory.path}/$fileName.v$version.bak')
          .writeAsString(text, flush: true);
      while (version < schemaVersion) {
        final ConfigMigration? step = migrations[version];
        if (step == null) {
          throw StateError('No migration from config version $version');
        }
        doc = step(doc);
        version++;
      }
      // A migrated file with a bad field is corrupt like any other: keep a
      // copy and start empty, do not crash at start (webdav-tls, design 7).
      final AppConfig migrated;
      try {
        migrated = AppConfig.fromJson(doc);
      } on FormatException catch (e) {
        return _recoverCorrupt(e.message);
      } on TypeError catch (e) {
        return _recoverCorrupt(e.toString());
      }
      await _write(migrated);
      await log?.add(
        LogLevel.info,
        'config.migrate',
        'Config migrated to version $schemaVersion',
      );
      return migrated;
    }

    try {
      return AppConfig.fromJson(doc);
    } on FormatException catch (e) {
      return _recoverCorrupt(e.message);
    } on TypeError catch (e) {
      return _recoverCorrupt(e.toString());
    }
  }

  Future<AppConfig> _recoverCorrupt(String reason) async {
    final DateTime t = _now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final String stamp =
        '${t.year.toString().padLeft(4, '0')}${two(t.month)}${two(t.day)}'
        'T${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
    final String copy = '${directory.path}/$fileName.corrupt-$stamp';
    // If the copy fails, let the error out: starting empty and saving would
    // overwrite the only copy of the user's settings.
    await _file.copy(copy);
    await log?.add(
      LogLevel.error,
      'config.load',
      'Config file is unreadable; starting empty. A copy was kept.',
      fields: <String, String>{'reason': reason, 'copy': copy},
    );
    return AppConfig.empty;
  }

  Future<void> _write(AppConfig config) async {
    final Map<String, Object?> doc = <String, Object?>{
      'schemaVersion': schemaVersion,
      ...config.toJson(),
    };
    final String text = const JsonEncoder.withIndent('  ').convert(doc);
    final File tmp = _tmp;
    final RandomAccessFile raf = await tmp.open(mode: FileMode.write);
    try {
      await raf.writeString(text);
      await raf.flush();
    } finally {
      await raf.close();
    }
    try {
      await _rename(tmp, _file.path);
    } catch (_) {
      try {
        await tmp.delete();
      } on FileSystemException {
        // Best effort.
      }
      rethrow;
    }
  }
}
