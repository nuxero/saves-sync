import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/rules/device_name.dart';

void main() {
  group('normalizeDeviceName', () {
    final cases = <(String, String, String)>[
      ('lowercase unchanged', 'laptop', 'laptop'),
      ('uppercase lowered', 'LAPTOP', 'laptop'),
      ('mixed case lowered', 'SteamDeck-2', 'steamdeck-2'),
      ('spaces are kept', ' Lap Top ', ' lap top '),
      ('non-ASCII capitals are kept', 'ÉÜ', 'ÉÜ'),
      ('empty stays empty', '', ''),
    ];
    for (final (desc, input, expected) in cases) {
      test(desc, () => expect(normalizeDeviceName(input), expected));
    }
  });

  group('validateDeviceName accepts', () {
    final cases = <(String, String, String)>[
      ('simple name', 'laptop', 'laptop'),
      ('uppercase converted', 'HandHeld', 'handheld'),
      ('digits only', '12345', '12345'),
      ('single character', 'a', 'a'),
      ('single dash', '-', '-'),
      ('dashes inside and at edges', '-a--b-', '-a--b-'),
      ('exactly 24 chars', 'a' * 24, 'a' * 24),
      ('24 chars after lowering', 'A' * 24, 'a' * 24),
    ];
    for (final (desc, input, expected) in cases) {
      test(desc, () {
        final r = validateDeviceName(input);
        expect(r, DeviceNameValid(expected));
        expect(r.isValid, isTrue);
      });
    }
  });

  group('validateDeviceName rejects', () {
    final cases = <(String, String, DeviceNameError)>[
      ('empty', '', const DeviceNameEmpty()),
      ('25 chars', 'a' * 25, const DeviceNameTooLong(25)),
      ('100 chars', 'a' * 100, const DeviceNameTooLong(100)),
      ('space inside', 'my laptop', const DeviceNameInvalidChars([' '])),
      (
        'leading space (not trimmed)',
        ' laptop',
        const DeviceNameInvalidChars([' ']),
      ),
      ('trailing newline', 'laptop\n', const DeviceNameInvalidChars(['\n'])),
      ('underscore', 'my_laptop', const DeviceNameInvalidChars(['_'])),
      (
        'dot and slash, distinct and ordered',
        'a.b/c.d',
        const DeviceNameInvalidChars(['.', '/']),
      ),
      ('accented letter', 'café', const DeviceNameInvalidChars(['é'])),
      ('CJK', 'デッキ', const DeviceNameInvalidChars(['デ', 'ッ', 'キ'])),
      (
        'emoji reported once as a whole character',
        'a😀b😀',
        const DeviceNameInvalidChars(['😀']),
      ),
      ('full-width digits', '１２', const DeviceNameInvalidChars(['１', '２'])),
      (
        'dotted capital I is not lowercased',
        'İstanbul',
        const DeviceNameInvalidChars(['İ']),
      ),
      (
        'Kelvin sign is not lowercased to k',
        '\u212aelvin',
        const DeviceNameInvalidChars(['\u212a']),
      ),
      (
        'invalid chars are reported before length',
        '${'a' * 30} ',
        const DeviceNameInvalidChars([' ']),
      ),
    ];
    for (final (desc, input, expected) in cases) {
      test(desc, () {
        final r = validateDeviceName(input);
        expect(r, expected);
        expect(r.isValid, isFalse);
      });
    }
  });

  group('invisible characters are reported by code point', () {
    final cases = <(String, String, String)>[
      ('zero-width space', 'deck\u200b', 'U+200B'),
      ('zero-width joiner', 'de\u200dck', 'U+200D'),
      ('byte order mark', '\ufeffdeck', 'U+FEFF'),
      ('no-break space', 'a\u00a0b', 'U+00A0'),
      ('soft hyphen', 'a\u00adb', 'U+00AD'),
      ('ideographic space', 'a\u3000b', 'U+3000'),
      ('variation selector', 'a\ufe0f', 'U+FE0F'),
      ('tab', 'a\tb', 'U+0009'),
    ];
    for (final (desc, input, expected) in cases) {
      test(desc, () {
        final r = validateDeviceName(input) as DeviceNameInvalidChars;
        expect(r.message, contains(expected));
      });
    }
    test('visible characters stay readable', () {
      final r = validateDeviceName('caf\u00e9') as DeviceNameInvalidChars;
      expect(r.message, contains('"\u00e9"'));
    });
  });

  group('error messages', () {
    test('empty message is not blank', () {
      expect(const DeviceNameEmpty().message, isNotEmpty);
    });
    test('too long message shows the limit and the length', () {
      final m = const DeviceNameTooLong(30).message;
      expect(m, contains('24'));
      expect(m, contains('30'));
    });
    test('invalid chars message names the characters', () {
      final m = const DeviceNameInvalidChars([' ', 'é', '\u0307']).message;
      expect(m, contains('space'));
      expect(m, contains('"é"'));
      expect(m, contains('U+0307'));
    });
  });

  test('isValidDeviceName matches validate for normalized names', () {
    expect(isValidDeviceName('laptop'), isTrue);
    expect(isValidDeviceName('Laptop'), isFalse);
    expect(isValidDeviceName(''), isFalse);
    expect(isValidDeviceName('a' * 25), isFalse);
  });
}
