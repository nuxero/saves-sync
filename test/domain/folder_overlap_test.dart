import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/folder_overlap.dart';

const String ext = 'content://com.android.externalstorage.documents';

String tree(String id) => '$ext/tree/${Uri.encodeComponent(id)}';

void main() {
  group('compareSegments', () {
    final cases = <(String, List<String>, List<String>, FolderRelation)>[
      ('same', ['a', 'b'], ['a', 'b'], FolderRelation.same),
      ('a inside b', ['a', 'b', 'c'], ['a', 'b'], FolderRelation.aInsideB),
      ('b inside a', ['a'], ['a', 'b'], FolderRelation.bInsideA),
      ('siblings', ['a', 'b'], ['a', 'c'], FolderRelation.disjoint),
      (
        'shared string prefix is not inside',
        ['a', 'save'],
        ['a', 'saves'],
        FolderRelation.disjoint,
      ),
      (
        'shared string prefix, other way',
        ['a', 'saves'],
        ['a', 'save'],
        FolderRelation.disjoint,
      ),
      ('different top', ['x'], ['y'], FolderRelation.disjoint),
      (
        'file system root contains all',
        ['a'],
        <String>[],
        FolderRelation.aInsideB,
      ),
      ('two roots', <String>[], <String>[], FolderRelation.same),
      ('case only', ['a', 'Saves'], ['a', 'saves'], FolderRelation.unknown),
      (
        'case only, deeper',
        ['a', 'Saves', 'x'],
        ['a', 'saves'],
        FolderRelation.unknown,
      ),
      (
        'case only in an outer part',
        ['A', 'x'],
        ['a', 'x', 'y'],
        FolderRelation.unknown,
      ),
      (
        'case differs but real difference too',
        ['A', 'x'],
        ['a', 'y'],
        FolderRelation.disjoint,
      ),
      (
        'exact match wins over case rule',
        ['a', 'b'],
        ['a', 'b', 'c'],
        FolderRelation.bInsideA,
      ),
    ];
    for (final (desc, a, b, want) in cases) {
      test(desc, () => expect(compareSegments(a, b), want));
      test('$desc (swapped)', () {
        final FolderRelation swapped = switch (want) {
          FolderRelation.aInsideB => FolderRelation.bInsideA,
          FolderRelation.bInsideA => FolderRelation.aInsideB,
          _ => want,
        };
        expect(compareSegments(b, a), swapped);
      });
    }
  });

  group('FolderRelation.overlaps', () {
    test('only disjoint does not overlap (R3.11)', () {
      for (final FolderRelation r in FolderRelation.values) {
        expect(r.overlaps, r != FolderRelation.disjoint, reason: '$r');
      }
    });
  });

  group('TreeUri.tryParse', () {
    test('reads authority and decoded document ID', () {
      final TreeUri t = TreeUri.tryParse('$ext/tree/primary%3AGames%2FHades')!;
      expect(t.authority, 'com.android.externalstorage.documents');
      expect(t.documentId, 'primary:Games/Hades');
    });
    test('accepts the document form, using the tree part', () {
      final TreeUri t = TreeUri.tryParse(
        '$ext/tree/primary%3AG/document/primary%3AG%2Fx',
      )!;
      expect(t.documentId, 'primary:G');
    });
    test('keeps the user ID in the authority', () {
      final TreeUri t = TreeUri.tryParse(
        'content://10@com.android.externalstorage.documents/tree/primary%3AG',
      )!;
      expect(t.authority, '10@com.android.externalstorage.documents');
    });
    final bad = <String>[
      '',
      'not a uri',
      'file:///sdcard/Saves',
      'content://com.android.externalstorage.documents/document/primary%3AG',
      'content://com.android.externalstorage.documents/tree/',
      'content://com.android.externalstorage.documents/tree/a/b',
      'content://com.android.externalstorage.documents/tree/a/document',
      'content:///tree/primary%3AG',
      'http://example.com/tree/x',
    ];
    for (final String s in bad) {
      test('rejects "$s"', () => expect(TreeUri.tryParse(s), isNull));
    }
  });

  group('compareTreeUris', () {
    final cases = <(String, String, String, FolderRelation)>[
      (
        'same folder',
        tree('primary:Saves'),
        tree('primary:Saves'),
        FolderRelation.same,
      ),
      (
        'same folder, encoded differently',
        '$ext/tree/primary:Saves',
        tree('primary:Saves'),
        FolderRelation.same,
      ),
      (
        'inside',
        tree('primary:Saves/Hades'),
        tree('primary:Saves'),
        FolderRelation.aInsideB,
      ),
      (
        'contains',
        tree('primary:Saves'),
        tree('primary:Saves/Hades/x'),
        FolderRelation.bInsideA,
      ),
      (
        'siblings',
        tree('primary:Saves/A'),
        tree('primary:Saves/B'),
        FolderRelation.disjoint,
      ),
      (
        'string prefix only',
        tree('primary:Saves'),
        tree('primary:Savesgame'),
        FolderRelation.disjoint,
      ),
      (
        'different volumes',
        tree('primary:Saves'),
        tree('1A2B-3C4D:Saves'),
        FolderRelation.disjoint,
      ),
      (
        'two USB drives, same names',
        tree('1A2B-3C4D:Saves'),
        tree('9F8E-7D6C:Saves'),
        FolderRelation.disjoint,
      ),
      (
        'USB drive folder inside',
        tree('1A2B-3C4D:Saves/Hades'),
        tree('1A2B-3C4D:Saves'),
        FolderRelation.aInsideB,
      ),
      (
        'volume root contains folder',
        tree('1A2B-3C4D:'),
        tree('1A2B-3C4D:Saves'),
        FolderRelation.bInsideA,
      ),
      (
        'home is primary:Documents',
        tree('home:Games'),
        tree('primary:Documents/Games'),
        FolderRelation.same,
      ),
      (
        'home root contains Documents child',
        tree('primary:Documents/G'),
        tree('home:'),
        FolderRelation.aInsideB,
      ),
      (
        'home vs unrelated primary folder',
        tree('home:Games'),
        tree('primary:Games'),
        FolderRelation.disjoint,
      ),
      (
        'case only',
        tree('primary:Saves'),
        tree('primary:saves'),
        FolderRelation.unknown,
      ),
      (
        'different providers',
        'content://com.example.provider/tree/x',
        tree('primary:Saves'),
        FolderRelation.unknown,
      ),
      (
        'downloads provider vs external storage',
        'content://com.android.providers.downloads.documents/tree/downloads',
        tree('primary:Download'),
        FolderRelation.unknown,
      ),
      (
        'other provider, same ID',
        'content://com.example.p/tree/abc',
        'content://com.example.p/tree/abc',
        FolderRelation.same,
      ),
      (
        'other provider, different IDs',
        'content://com.example.p/tree/abc',
        'content://com.example.p/tree/abc%2Fdef',
        FolderRelation.unknown,
      ),
      (
        'other provider, different case of host',
        'content://Com.Example.P/tree/abc',
        'content://com.example.p/tree/abc',
        FolderRelation.same,
      ),
      (
        'different Android users',
        'content://10@com.android.externalstorage.documents/tree/primary%3AS',
        tree('primary:S'),
        FolderRelation.unknown,
      ),
      (
        'garbage on one side',
        'nonsense',
        tree('primary:Saves'),
        FolderRelation.unknown,
      ),
      ('garbage on both sides', 'a', 'b', FolderRelation.unknown),
      (
        'document ID without a volume',
        '$ext/tree/justtext',
        tree('primary:Saves'),
        FolderRelation.unknown,
      ),
      (
        'lookalike authority is not the external provider',
        'content://evil.com.android.externalstorage.documents/tree/primary%3AS',
        'content://evil.com.android.externalstorage.documents/tree/primary%3AS%2Fx',
        FolderRelation.unknown,
      ),
    ];
    for (final (desc, a, b, want) in cases) {
      test(desc, () => expect(compareTreeUris(a, b), want));
    }
  });
}
