import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/file_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/domain/operation_journal.dart';

JournalRecord rec(String id, {int minute = 0, Map<String, String>? fields}) =>
    JournalRecord(
      id: id,
      kind: 'push',
      gameId: 'g1',
      started: DateTime.utc(2025, 1, 1, 0, minute),
      fields: fields ?? const <String, String>{'phase': 'uploading'},
    );

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('journal_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  group('FileOperationJournal', () {
    test('an empty journal reads as empty', () async {
      expect(await FileOperationJournal(dir).readAll(), isEmpty);
    });

    test('put, update and remove round trip through a new instance', () async {
      final FileOperationJournal j = FileOperationJournal(dir);
      await j.put(rec('a'));
      await j.update('a', <String, String>{'phase': 'renaming', 'x': 'y'});
      final List<JournalRecord> read = await FileOperationJournal(dir)
          .readAll();
      expect(read, hasLength(1));
      expect(read.single.fields, <String, String>{
        'phase': 'renaming',
        'x': 'y',
      });
      await j.remove('a');
      expect(await FileOperationJournal(dir).readAll(), isEmpty);
    });

    test('two records come back oldest first', () async {
      final FileOperationJournal j = FileOperationJournal(dir);
      await j.put(rec('late', minute: 5));
      await j.put(rec('early', minute: 1));
      expect((await j.readAll()).map((JournalRecord r) => r.id), <String>[
        'early',
        'late',
      ]);
    });

    test('put replaces a record with the same id', () async {
      final FileOperationJournal j = FileOperationJournal(dir);
      await j.put(rec('a'));
      await j.put(rec('a', fields: <String, String>{'phase': 'renaming'}));
      expect((await j.readAll()).single.fields['phase'], 'renaming');
    });

    test('a corrupt file is moved aside and reads as empty', () async {
      File('${dir.path}/operations.journal').writeAsStringSync('{not json');
      final FileOperationJournal j = FileOperationJournal(dir);
      expect(await j.readAll(), isEmpty);
      expect(File('${dir.path}/operations.journal.corrupt').existsSync(), true);
      await j.put(rec('a'));
      expect(await j.readAll(), hasLength(1));
    });

    test('a record that cannot be read is skipped, others stay', () async {
      File('${dir.path}/operations.journal').writeAsStringSync(
        '[{"id": 1}, {"id":"ok","kind":"push","game":"g","started":'
        '"2025-01-01T00:00:00.000Z","fields":{}}]',
      );
      final List<JournalRecord> r = await FileOperationJournal(dir).readAll();
      expect(r.single.id, 'ok');
    });

    test('put throws when the folder is gone, remove does not', () async {
      final Directory gone = Directory('${dir.path}/missing');
      final FileOperationJournal j = FileOperationJournal(gone);
      await expectLater(j.put(rec('a')), throwsA(isA<FileSystemException>()));
      await j.remove('a');
      expect(await j.readAll(), isEmpty);
    });

    test('update of a missing record throws', () async {
      await expectLater(
        FileOperationJournal(dir).update('nope', <String, String>{}),
        throwsStateError,
      );
    });

    test('parallel writes all land', () async {
      final FileOperationJournal j = FileOperationJournal(dir);
      await Future.wait(<Future<void>>[
        for (int i = 0; i < 20; i++) j.put(rec('r$i', minute: i)),
      ]);
      expect(await j.readAll(), hasLength(20));
    });

    test('the file holds no label or locator', () async {
      final FileOperationJournal j = FileOperationJournal(dir);
      await j.put(rec('a'));
      final String text = File('${dir.path}/operations.journal')
          .readAsStringSync();
      expect(text, isNot(contains('label')));
    });
  });

  group('InMemoryOperationJournal', () {
    test('behaves like the file journal', () async {
      final InMemoryOperationJournal j = InMemoryOperationJournal();
      await j.put(rec('a'));
      await j.update('a', <String, String>{'phase': 'renaming'});
      expect((await j.readAll()).single.fields['phase'], 'renaming');
      j.failNextWrite = StateError('disk full');
      await expectLater(j.put(rec('b')), throwsStateError);
      await j.put(rec('b'));
      await j.remove('a');
      expect((await j.readAll()).single.id, 'b');
    });
  });
}
