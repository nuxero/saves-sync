import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/snapshot_name.dart';
import 'package:save_sync/domain/rules/snapshot_naming.dart';

SnapshotName sn(String s) => SnapshotName.tryParse(s)!;

void main() {
  group('SnapshotName.folderName (format)', () {
    final cases = <(String, DateTime, String, String)>[
      (
        'typical',
        DateTime.utc(2025, 1, 12, 14, 30, 5),
        'handheld',
        '2025-01-12_14-30-05_handheld',
      ),
      (
        'single digits are zero padded',
        DateTime.utc(2025, 3, 4, 5, 6, 7),
        'a',
        '2025-03-04_05-06-07_a',
      ),
      (
        'midnight',
        DateTime.utc(2025, 12, 31, 0, 0, 0),
        'x',
        '2025-12-31_00-00-00_x',
      ),
      (
        'last second of the year',
        DateTime.utc(2025, 12, 31, 23, 59, 59),
        'x',
        '2025-12-31_23-59-59_x',
      ),
      (
        'leap day',
        DateTime.utc(2024, 2, 29, 12, 0, 0),
        'x',
        '2024-02-29_12-00-00_x',
      ),
      (
        'year 1 is padded to 4 digits',
        DateTime.utc(1, 1, 1),
        'x',
        '0001-01-01_00-00-00_x',
      ),
      (
        'year 9999',
        DateTime.utc(9999, 12, 31, 23, 59, 59),
        'x',
        '9999-12-31_23-59-59_x',
      ),
      (
        'device name with dashes and digits',
        DateTime.utc(2025, 1, 1),
        'deck-2',
        '2025-01-01_00-00-00_deck-2',
      ),
      (
        'fraction truncated, not rounded',
        DateTime.utc(2025, 1, 12, 12, 0, 5, 999, 999),
        'x',
        '2025-01-12_12-00-05_x',
      ),
      (
        'non-UTC input is converted to UTC',
        DateTime.utc(2025, 6, 1, 23, 30, 0).toLocal(),
        'x',
        '2025-06-01_23-30-00_x',
      ),
    ];
    for (final (desc, t, device, expected) in cases) {
      test(desc, () => expect(SnapshotName(t, device).folderName, expected));
    }

    test('name is safe on FAT, exFAT and NTFS', () {
      final name = SnapshotName(
        DateTime.utc(2025, 1, 12, 14, 30, 5),
        'a-b-1',
      ).folderName;
      expect(RegExp(r'^[0-9a-z_-]+$').hasMatch(name), isTrue);
      expect(name.contains(':'), isFalse);
    });

    test('longest name is 44 characters', () {
      expect(SnapshotName(DateTime.utc(2025), 'a' * 24).folderName.length, 44);
    });

    test('rejects invalid device names and years', () {
      expect(
        () => SnapshotName(DateTime.utc(2025), 'Laptop'),
        throwsArgumentError,
      );
      expect(() => SnapshotName(DateTime.utc(2025), ''), throwsArgumentError);
      expect(
        () => SnapshotName(DateTime.utc(2025), 'a' * 25),
        throwsArgumentError,
      );
      expect(
        () => SnapshotName(DateTime.utc(2025), 'a_b'),
        throwsArgumentError,
      );
      expect(() => SnapshotName(DateTime.utc(10000), 'a'), throwsArgumentError);
      expect(() => SnapshotName(DateTime.utc(0), 'a'), throwsArgumentError);
    });
  });

  group('SnapshotName.tryParse accepts', () {
    final cases = <(String, String, DateTime, String)>[
      (
        'typical',
        '2025-01-12_14-30-05_handheld',
        DateTime.utc(2025, 1, 12, 14, 30, 5),
        'handheld',
      ),
      (
        'leap day in leap year',
        '2024-02-29_00-00-00_a',
        DateTime.utc(2024, 2, 29),
        'a',
      ),
      (
        'century leap year',
        '2000-02-29_00-00-00_a',
        DateTime.utc(2000, 2, 29),
        'a',
      ),
      (
        'device with dashes',
        '2025-01-01_00-00-00_steam-deck-2',
        DateTime.utc(2025),
        'steam-deck-2',
      ),
      (
        'device of only dashes',
        '2025-01-01_00-00-00_---',
        DateTime.utc(2025),
        '---',
      ),
      (
        'device of 24 chars',
        '2025-01-01_00-00-00_${'a' * 24}',
        DateTime.utc(2025),
        'a' * 24,
      ),
      (
        '23:59:59',
        '2025-12-31_23-59-59_x',
        DateTime.utc(2025, 12, 31, 23, 59, 59),
        'x',
      ),
    ];
    for (final (desc, input, t, device) in cases) {
      test(desc, () {
        final s = SnapshotName.tryParse(input);
        expect(s, isNotNull);
        expect(s!.timestamp, t);
        expect(s.timestamp.isUtc, isTrue);
        expect(s.deviceName, device);
        expect(s.folderName, input);
      });
    }
  });

  group('SnapshotName.tryParse returns null for', () {
    final cases = <(String, String)>[
      ('empty string', ''),
      ('plain folder name', 'saves'),
      ('colons in time', '2025-01-12_14:30:05_handheld'),
      ('space instead of underscore', '2025-01-12 14-30-05_handheld'),
      ('ISO T separator', '2025-01-12T14-30-05_handheld'),
      (
        'dashes instead of underscore before device',
        '2025-01-12_14-30-05-handheld',
      ),
      ('missing device', '2025-01-12_14-30-05'),
      ('missing device but trailing underscore', '2025-01-12_14-30-05_'),
      ('missing seconds', '2025-01-12_14-30_handheld'),
      ('missing time', '2025-01-12_handheld'),
      ('two-digit year', '25-01-12_14-30-05_handheld'),
      ('unpadded month', '2025-1-12_14-30-05_handheld'),
      ('uppercase device', '2025-01-12_14-30-05_Handheld'),
      ('device of 25 chars', '2025-01-01_00-00-00_${'a' * 25}'),
      ('device with underscore', '2025-01-01_00-00-00_a_b'),
      ('device with dot', '2025-01-01_00-00-00_a.b'),
      ('device with unicode', '2025-01-01_00-00-00_caf\u00e9'),
      ('month 13', '2025-13-01_00-00-00_a'),
      ('month 00', '2025-00-01_00-00-00_a'),
      ('day 00', '2025-01-00_00-00-00_a'),
      ('day 32', '2025-01-32_00-00-00_a'),
      ('30 February', '2025-02-30_00-00-00_a'),
      ('29 February in a non-leap year', '2025-02-29_00-00-00_a'),
      ('29 February in 1900', '1900-02-29_00-00-00_a'),
      ('31 April', '2025-04-31_00-00-00_a'),
      ('hour 24', '2025-01-01_24-00-00_a'),
      ('minute 60', '2025-01-01_00-60-00_a'),
      ('second 60 (leap second)', '2025-01-01_00-00-60_a'),
      ('year 0000', '0000-01-01_00-00-00_a'),
      ('full-width digits', '２０２５-01-12_14-30-05_a'),
      ('Arabic-Indic digits', '٢٠٢٥-01-12_14-30-05_a'),
      ('trailing slash', '2025-01-12_14-30-05_handheld/'),
      ('trailing newline', '2025-01-12_14-30-05_handheld\n'),
      ('leading space', ' 2025-01-12_14-30-05_handheld'),
      ('trailing space', '2025-01-12_14-30-05_handheld '),
      ('leading slash', '/2025-01-12_14-30-05_handheld'),
      ('extra suffix after device', '2025-01-12_14-30-05_handheld.bak'),
      ('extra prefix', 'x2025-01-12_14-30-05_handheld'),
      ('partial folder', '.partial-2025-01-12_14-30-05_handheld'),
      (
        'nested partial folder',
        '.partial-.partial-2025-01-12_14-30-05_handheld',
      ),
      ('hidden folder', '.2025-01-12_14-30-05_handheld'),
      ('two names joined', '2025-01-12_14-30-05_a2025-01-12_14-30-05_b'),
    ];
    for (final (desc, input) in cases) {
      test(desc, () => expect(SnapshotName.tryParse(input), isNull));
    }
  });

  group('PartialSnapshot', () {
    test('folderNameFor adds the prefix', () {
      final s = sn('2025-01-15_08-00-00_laptop');
      expect(
        PartialSnapshot.folderNameFor(s),
        '.partial-2025-01-15_08-00-00_laptop',
      );
    });

    final parses = <(String, String, String?)>[
      (
        'valid partial',
        '.partial-2025-01-15_08-00-00_laptop',
        '2025-01-15_08-00-00_laptop',
      ),
      ('plain snapshot is not partial', '2025-01-15_08-00-00_laptop', null),
      ('prefix only', '.partial-', null),
      ('prefix with junk', '.partial-saves', null),
      ('nested prefix', '.partial-.partial-2025-01-15_08-00-00_laptop', null),
      ('prefix typo', '.partia-2025-01-15_08-00-00_laptop', null),
      ('uppercase prefix', '.PARTIAL-2025-01-15_08-00-00_laptop', null),
      (
        'partial with invalid date',
        '.partial-2025-02-30_08-00-00_laptop',
        null,
      ),
      ('empty', '', null),
    ];
    for (final (desc, input, expected) in parses) {
      test(
        'tryParse: $desc',
        () => expect(PartialSnapshot.tryParse(input)?.folderName, expected),
      );
    }
  });

  group('ordering', () {
    test('different seconds: later is greater', () {
      expect(
        sn('2025-01-01_00-00-01_a').compareTo(sn('2025-01-01_00-00-00_a')),
        greaterThan(0),
      );
    });

    test('same second, different devices: ordered by device name', () {
      expect(
        sn('2025-01-01_00-00-00_a').compareTo(sn('2025-01-01_00-00-00_b')),
        lessThan(0),
      );
      expect(
        sn('2025-01-01_00-00-00_b').compareTo(sn('2025-01-01_00-00-00_a')),
        greaterThan(0),
      );
    });

    test('same second, same device: equal', () {
      final a = sn('2025-01-01_00-00-00_a');
      final b = sn('2025-01-01_00-00-00_a');
      expect(a.compareTo(b), 0);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('timestamp wins over device name', () {
      expect(
        sn('2025-01-01_00-00-01_a').compareTo(sn('2025-01-01_00-00-00_z')),
        greaterThan(0),
      );
    });

    test('device order is by code unit: digit < dash < letter... checked by String.compareTo', () {
      expect(
        sn('2025-01-01_00-00-00_1').compareTo(sn('2025-01-01_00-00-00_a')),
        lessThan(0),
      );
      expect(
        sn('2025-01-01_00-00-00_a-b').compareTo(sn('2025-01-01_00-00-00_a')),
        greaterThan(0),
      );
    });

    final sortCases = <(String, List<String>, List<String>)>[
      ('empty', [], []),
      (
        'unsorted input',
        [
          '2025-01-02_00-00-00_a',
          '2025-01-01_00-00-00_a',
          '2025-01-03_00-00-00_a',
        ],
        [
          '2025-01-03_00-00-00_a',
          '2025-01-02_00-00-00_a',
          '2025-01-01_00-00-00_a',
        ],
      ),
      (
        'same-second tie: newest-first is the reverse of ascending device order',
        [
          '2025-01-01_00-00-00_a',
          '2025-01-01_00-00-00_c',
          '2025-01-01_00-00-00_b',
        ],
        [
          '2025-01-01_00-00-00_c',
          '2025-01-01_00-00-00_b',
          '2025-01-01_00-00-00_a',
        ],
      ),
      (
        'across a year boundary',
        ['2024-12-31_23-59-59_a', '2025-01-01_00-00-00_a'],
        ['2025-01-01_00-00-00_a', '2024-12-31_23-59-59_a'],
      ),
      (
        'tie plus different time',
        [
          '2025-01-01_00-00-00_b',
          '2025-01-01_00-00-01_a',
          '2025-01-01_00-00-00_a',
        ],
        [
          '2025-01-01_00-00-01_a',
          '2025-01-01_00-00-00_b',
          '2025-01-01_00-00-00_a',
        ],
      ),
    ];
    for (final (desc, input, expected) in sortCases) {
      test('sortNewestFirst: $desc', () {
        final out = sortNewestFirst(input.map(sn))
            .map((s) => s.folderName)
            .toList();
        expect(out, expected);
      });
    }

    test('sortNewestFirst does not modify its input', () {
      final input = [sn('2025-01-01_00-00-00_a'), sn('2025-01-02_00-00-00_a')];
      sortNewestFirst(input);
      expect(input.first.folderName, '2025-01-01_00-00-00_a');
    });

    test('the same set sorts the same in any input order', () {
      final names = [
        '2025-01-01_00-00-00_a',
        '2025-01-01_00-00-00_b',
        '2025-01-01_00-00-01_c',
        '2024-01-01_00-00-00_a',
      ];
      final rnd = Random(7);
      final expected = sortNewestFirst(names.map(sn))
          .map((s) => s.folderName)
          .toList();
      for (var i = 0; i < 20; i++) {
        final shuffled = [...names]..shuffle(rnd);
        expect(
          sortNewestFirst(shuffled.map(sn)).map((s) => s.folderName).toList(),
          expected,
        );
      }
    });
  });

  group('filterSnapshots', () {
    test('keeps valid names and ignores partial and malformed ones', () {
      final out = filterSnapshots([
        '2025-01-12_14-30-05_handheld',
        '.partial-2025-01-15_08-00-00_laptop',
        'notes',
        '2025-01-14_21-02-47_laptop',
        '2025-02-30_00-00-00_laptop',
        '',
        'Thumbs.db',
        '2025-01-12_14-30-05_handheld/',
      ]);
      expect(out.map((s) => s.folderName), [
        '2025-01-12_14-30-05_handheld',
        '2025-01-14_21-02-47_laptop',
      ]);
    });

    test('empty input', () => expect(filterSnapshots(const []), isEmpty));
    test(
      'only junk',
      () => expect(filterSnapshots(['.partial-x', 'a', '1']), isEmpty),
    );
  });

  group('round trip', () {
    test('tryParse(format(x)) == x for generated names', () {
      final rnd = Random(42);
      const chars = 'abcdefghijklmnopqrstuvwxyz0123456789-';
      for (var i = 0; i < 2000; i++) {
        final t = DateTime.utc(
          1 + rnd.nextInt(9999),
          1,
          1,
        ).add(Duration(seconds: rnd.nextInt(366 * 24 * 3600)));
        final len = 1 + rnd.nextInt(24);
        final device = List.generate(
          len,
          (_) => chars[rnd.nextInt(chars.length)],
        ).join();
        final name = SnapshotName(t, device);
        final parsed = SnapshotName.tryParse(name.folderName);
        expect(parsed, name, reason: name.folderName);
        expect(
          PartialSnapshot.tryParse(PartialSnapshot.folderNameFor(name)),
          name,
        );
        expect(
          SnapshotName.tryParse(PartialSnapshot.folderNameFor(name)),
          isNull,
        );
      }
    });

    test('ordering of names equals ordering of folder-name strings', () {
      // Fixed-width fields mean string order is time order for equal devices.
      final rnd = Random(3);
      for (var i = 0; i < 500; i++) {
        final a = SnapshotName(
          DateTime.utc(
            2000 + rnd.nextInt(50),
            1 + rnd.nextInt(12),
            1 + rnd.nextInt(28),
            rnd.nextInt(24),
            rnd.nextInt(60),
            rnd.nextInt(60),
          ),
          'x',
        );
        final b = SnapshotName(
          DateTime.utc(
            2000 + rnd.nextInt(50),
            1 + rnd.nextInt(12),
            1 + rnd.nextInt(28),
            rnd.nextInt(24),
            rnd.nextInt(60),
            rnd.nextInt(60),
          ),
          'x',
        );
        expect(a.compareTo(b).sign, a.folderName.compareTo(b.folderName).sign);
      }
    });
  });
}
