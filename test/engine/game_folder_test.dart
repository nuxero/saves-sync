import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/engine/game_folder.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/snapshot_trees.dart';

RemoteEntry _dir(String n) => RemoteEntry(name: n, type: EntryType.directory);
RemoteEntry _file(String n) => RemoteEntry(name: n, type: EntryType.file);

void main() {
  group('look-alike names', () {
    for (final NameRow r in lookAlikeRows) {
      test(
        '${r.isDir ? 'folder' : 'file'} "${r.name}" is ${r.expected.name}',
        () {
          final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
            r.isDir ? _dir(r.name) : _file(r.name),
          ]);
          expect(c.snapshots.length, r.expected == NameClass.snapshot ? 1 : 0);
          expect(c.partials.length, r.expected == NameClass.partial ? 1 : 0);
          expect(c.ignored, r.expected == NameClass.ignored ? 1 : 0);
        },
      );
    }

    test('the whole table at once', () {
      final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
        for (final NameRow r in lookAlikeRows)
          r.isDir ? _dir(r.name) : _file(r.name),
      ]);
      expect(c.snapshots, hasLength(rowsOf(NameClass.snapshot).length));
      expect(c.partials, hasLength(rowsOf(NameClass.partial).length));
      expect(c.ignored, rowsOf(NameClass.ignored).length);
    });
  });

  test(
    'a partial of a name that also exists as a snapshot stays a partial',
    () {
      final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
        _dir('2025-01-12_14-30-05_a'),
        _dir('.partial-2025-01-12_14-30-05_a'),
      ]);
      expect(c.snapshots, hasLength(1));
      expect(c.partials, hasLength(1));
      expect(c.ignored, 0);
    },
  );

  test('a repeated name is kept once and not counted as ignored', () {
    final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
      _dir('2025-01-12_14-30-05_a'),
      _dir('2025-01-12_14-30-05_a'),
      _dir('.partial-2025-01-12_14-30-06_a'),
      _dir('.partial-2025-01-12_14-30-06_a'),
    ]);
    expect(c.snapshots, hasLength(1));
    expect(c.partials, hasLength(1));
    expect(c.ignored, 0);
  });

  test('sorts newest first, equal timestamps by device name descending', () {
    final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
      _dir('2025-01-12_14-30-05_alpha'),
      _dir('2025-01-13_09-00-00_a'),
      _dir('2025-01-12_14-30-05_zulu'),
      _dir('2024-12-31_23-59-59_a'),
    ]);
    expect(c.snapshots.map((SnapshotName n) => n.folderName), <String>[
      '2025-01-13_09-00-00_a',
      '2025-01-12_14-30-05_zulu',
      '2025-01-12_14-30-05_alpha',
      '2024-12-31_23-59-59_a',
    ]);
  });

  test('partials are sorted newest first', () {
    final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
      _dir('.partial-2025-01-01_00-00-00_a'),
      _dir('.partial-2025-02-01_00-00-00_a'),
    ]);
    expect(c.partials.first.folderName, '2025-02-01_00-00-00_a');
  });

  test('empty input', () {
    final GameFolderContents c = classifyGameFolder(const <RemoteEntry>[]);
    expect(c.snapshots, isEmpty);
    expect(c.partials, isEmpty);
    expect(c.ignored, 0);
  });

  test('the result lists cannot be changed', () {
    final GameFolderContents c = classifyGameFolder(<RemoteEntry>[
      _dir('2025-01-12_14-30-05_a'),
    ]);
    expect(() => c.snapshots.add(c.snapshots.first), throwsUnsupportedError);
  });
}
