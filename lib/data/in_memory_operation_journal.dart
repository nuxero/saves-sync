import '../domain/operation_journal.dart';

/// [OperationJournal] in memory, for tests.
class InMemoryOperationJournal implements OperationJournal {
  final Map<String, JournalRecord> records = <String, JournalRecord>{};

  /// When set, the next `put` or `update` throws this and clears it.
  Object? failNextWrite;

  /// Number of `put` and `update` calls that succeeded.
  int writes = 0;

  void _check() {
    final Object? e = failNextWrite;
    if (e != null) {
      failNextWrite = null;
      throw e;
    }
  }

  @override
  Future<void> put(JournalRecord record) async {
    _check();
    records[record.id] = record;
    writes++;
  }

  @override
  Future<void> update(String id, Map<String, String> fields) async {
    _check();
    final JournalRecord? r = records[id];
    if (r == null) throw StateError('No journal record $id');
    records[id] = r.withFields(fields);
    writes++;
  }

  @override
  Future<void> remove(String id) async {
    records.remove(id);
  }

  @override
  Future<List<JournalRecord>> readAll() async => <JournalRecord>[
    ...records.values,
  ]..sort((JournalRecord a, JournalRecord b) => a.started.compareTo(b.started));
}
