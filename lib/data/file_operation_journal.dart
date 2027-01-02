import 'dart:convert';
import 'dart:io';

import '../domain/operation_journal.dart';
import 'async_queue.dart';

/// [OperationJournal] in a JSON file in the app data folder (spec `push`,
/// design 8.1). Writes go to a temporary file that is flushed and renamed over
/// the real one, like `JsonConfigRepository`.
class FileOperationJournal implements OperationJournal {
  static const String fileName = 'operations.journal';

  final Directory directory;
  final AsyncQueue _queue = AsyncQueue();
  static int _tmpCounter = 0;

  FileOperationJournal(this.directory);

  File get _file => File('${directory.path}/$fileName');

  /// Reads the file. A file that does not parse is renamed to
  /// `operations.journal.corrupt` and counts as empty.
  Future<Map<String, JournalRecord>> _read() async {
    final File f = _file;
    String text;
    try {
      text = await f.readAsString();
    } on FileSystemException {
      return <String, JournalRecord>{};
    }
    final Map<String, JournalRecord> out = <String, JournalRecord>{};
    try {
      final Object? doc = jsonDecode(text);
      if (doc is! List) throw const FormatException('not a list');
      for (final Object? e in doc) {
        try {
          final JournalRecord r = JournalRecord.fromJson(
            Map<String, Object?>.from(e! as Map),
          );
          out[r.id] = r;
        } catch (_) {
          // A record that cannot be read is skipped.
        }
      }
    } on FormatException {
      try {
        await f.rename('${f.path}.corrupt');
      } on FileSystemException {
        // Best effort.
      }
      return <String, JournalRecord>{};
    }
    return out;
  }

  Future<void> _write(Map<String, JournalRecord> records) async {
    final String text = jsonEncode(<Object?>[
      for (final JournalRecord r in records.values) r.toJson(),
    ]);
    final File tmp = File(
      '${directory.path}/$fileName.$pid.${_tmpCounter++}.tmp',
    );
    final RandomAccessFile raf = await tmp.open(mode: FileMode.write);
    try {
      await raf.writeString(text);
      await raf.flush();
    } finally {
      await raf.close();
    }
    try {
      await tmp.rename(_file.path);
    } catch (_) {
      try {
        await tmp.delete();
      } on FileSystemException {
        // Best effort.
      }
      rethrow;
    }
  }

  @override
  Future<void> put(JournalRecord record) => _queue.run(() async {
    final Map<String, JournalRecord> all = await _read();
    all[record.id] = record;
    await _write(all);
  });

  @override
  Future<void> update(String id, Map<String, String> fields) =>
      _queue.run(() async {
        final Map<String, JournalRecord> all = await _read();
        final JournalRecord? r = all[id];
        if (r == null) throw StateError('No journal record $id');
        all[id] = r.withFields(fields);
        await _write(all);
      });

  @override
  Future<void> remove(String id) async {
    try {
      await _queue.run(() async {
        final Map<String, JournalRecord> all = await _read();
        if (all.remove(id) == null) return;
        await _write(all);
      });
    } catch (_) {
      // Never throws: a record that stays is cleaned up at the next start.
    }
  }

  @override
  Future<List<JournalRecord>> readAll() async {
    try {
      final Map<String, JournalRecord> all = await _queue.run(_read);
      return <JournalRecord>[...all.values]..sort(
        (JournalRecord a, JournalRecord b) => a.started.compareTo(b.started),
      );
    } catch (_) {
      return <JournalRecord>[];
    }
  }
}
