import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/rules/ascii.dart';
import 'package:save_sync/domain/rules/game_folder_name.dart';

Game game(String id, String label, String remote) =>
    Game(id: id, label: label, remoteId: remote, targetFolder: '/x/$id');

void main() {
  group('gameFolderName', () {
    final cases = <(String, String, String)>[
      // Plain labels
      ('simple', 'Hades', 'hades'),
      ('spaces become dashes', 'Hades II', 'hades-ii'),
      ('outer spaces trimmed', '  Hades  ', 'hades'),
      ('digits kept', 'Game 2077', 'game-2077'),
      ('already a folder name', 'the-witcher-3', 'the-witcher-3'),
      // Runs and edges
      (
        'punctuation run is one dash',
        'The Witcher 3: Wild Hunt',
        'the-witcher-3-wild-hunt',
      ),
      ('many symbols in a row', 'a!@#\$%^&*()b', 'a-b'),
      ('doubled dashes collapse', 'a--b', 'a-b'),
      ('underscore is a separator', 'a_b', 'a-b'),
      ('leading symbols removed', '***Hades', 'hades'),
      ('trailing symbols removed', 'Hades!!!', 'hades'),
      ('tab and newline are separators', 'a\tb\nc', 'a-b-c'),
      ('label differing only in symbols collides', 'hades!', 'hades'),
      // Unicode
      ('precomposed accent splits the word', 'Pokémon', 'pok-mon'),
      (
        'decomposed accent: combining mark is a separator',
        'Poke\u0301mon',
        'poke-mon',
      ),
      ('accented capital', 'ÉCOLE', 'cole'),
      ('German sharp s', 'Straße', 'stra-e'),
      ('CJK between ASCII', 'Hades ハデス II', 'hades-ii'),
      ('emoji between ASCII', 'Hades 🎮 II', 'hades-ii'),
      ('emoji pair (surrogates) is one separator', 'a😀😀b', 'a-b'),
      ('full-width digits are not digits', '１２３', ''),
      ('full-width letters are not letters', 'Ｈades', 'ades'),
      (
        'Turkish dotted capital I is not lowercased to i',
        'İstanbul',
        'stanbul',
      ),
      ('Kelvin sign is not lowercased to k', '\u212aelvin', 'elvin'),
      ('right-to-left text', 'لعبة 7', '7'),
      ('non-breaking space is a separator', 'a\u00a0b', 'a-b'),
      ('zero-width space is a separator', 'a\u200bb', 'a-b'),
      // Becomes empty
      ('empty label', '', ''),
      ('spaces only', '   ', ''),
      ('punctuation only', '!!! ???', ''),
      ('dashes only', '---', ''),
      ('non-Latin only (Japanese)', 'ハデス', ''),
      ('non-Latin only (Cyrillic)', 'Игра', ''),
      ('emoji only', '🎮', ''),
      // Size
      ('very long label is not truncated', 'a' * 500, 'a' * 500),
    ];
    for (final (desc, label, expected) in cases) {
      test(desc, () => expect(gameFolderName(label), expected));
    }

    test('is idempotent on its own output', () {
      for (final (_, label, _) in cases) {
        final once = gameFolderName(label);
        expect(gameFolderName(once), once, reason: label);
      }
    });

    test('output only contains a-z, 0-9 and inner dashes', () {
      final ok = RegExp(r'^([a-z0-9]+(-[a-z0-9]+)*)?$');
      for (final (_, label, _) in cases) {
        expect(ok.hasMatch(gameFolderName(label)), isTrue, reason: label);
      }
    });
  });

  group('asciiLowercase', () {
    test('lowers only A-Z', () {
      expect(
        asciiLowercase('ABCxyz019É\u0130\u212a'),
        'abcxyz019É\u0130\u212a',
      );
    });
  });

  group('folderNameChanges', () {
    final cases = <(String, String, String, bool)>[
      ('same label', 'Hades', 'Hades', false),
      ('case only', 'Hades', 'HADES', false),
      ('punctuation only', 'Hades', 'Hades!', false),
      ('spacing only', 'Hades II', 'Hades   II', false),
      ('different word', 'Hades', 'Hades II', true),
      ('becomes empty', 'Hades', 'ハデス', true),
    ];
    for (final (desc, a, b, expected) in cases) {
      test(desc, () => expect(folderNameChanges(a, b), expected));
    }
  });

  group('validateGameLabel', () {
    final games = <Game>[
      game('1', 'Hades', 'r1'),
      game('2', 'Celeste', 'r1'),
      game('3', 'Hollow Knight', 'r2'),
    ];

    test('accepts a new label and returns the folder name', () {
      final r = validateGameLabel(
        label: 'Dead Cells',
        remoteId: 'r1',
        otherGames: games,
      );
      expect(r, isA<GameLabelOk>());
      expect((r as GameLabelOk).folderName, 'dead-cells');
    });

    final rejected = <(String, String, String, Type)>[
      ('empty label', '', 'r1', GameLabelEmpty),
      ('spaces only', '   ', 'r1', GameLabelEmpty),
      ('punctuation only', '!!!', 'r1', GameFolderNameEmpty),
      ('non-Latin only', 'ハデス', 'r1', GameFolderNameEmpty),
      ('same label on same remote', 'Hades', 'r1', GameFolderNameDuplicate),
      (
        'different text, same folder name',
        'hades!!',
        'r1',
        GameFolderNameDuplicate,
      ),
      (
        'different spacing, same folder name',
        '  HADES ',
        'r1',
        GameFolderNameDuplicate,
      ),
    ];
    for (final (desc, label, remote, type) in rejected) {
      test('rejects: $desc', () {
        final r = validateGameLabel(
          label: label,
          remoteId: remote,
          otherGames: games,
        );
        expect(r.runtimeType, type);
      });
    }

    test('duplicate result names the conflicting game', () {
      final r = validateGameLabel(
        label: 'hades',
        remoteId: 'r1',
        otherGames: games,
      );
      r as GameFolderNameDuplicate;
      expect(r.conflictingGame.id, '1');
      expect(r.folderName, 'hades');
      expect(r.message, contains('Hades'));
    });

    test('same folder name on another remote is allowed', () {
      final r = validateGameLabel(
        label: 'Hades',
        remoteId: 'r2',
        otherGames: games,
      );
      expect(r, isA<GameLabelOk>());
    });

    test('editing a game ignores itself', () {
      final r = validateGameLabel(
        label: 'HADES',
        remoteId: 'r1',
        otherGames: games,
        editingGameId: '1',
      );
      expect(r, isA<GameLabelOk>());
    });

    test('editing a game still conflicts with other games', () {
      final r = validateGameLabel(
        label: 'Celeste',
        remoteId: 'r1',
        otherGames: games,
        editingGameId: '1',
      );
      expect(r, isA<GameFolderNameDuplicate>());
    });

    test('no other games', () {
      final r = validateGameLabel(
        label: 'Hades',
        remoteId: 'r1',
        otherGames: const [],
      );
      expect(r, isA<GameLabelOk>());
    });
  });
}
