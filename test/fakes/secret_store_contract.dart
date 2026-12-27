import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/secret_store.dart';

/// Opens a store over fresh, empty storage.
typedef CreateSecretStore = Future<SecretStore> Function();

/// Opens another store over the same storage as the latest [CreateSecretStore]
/// call, as after an app restart.
typedef ReopenSecretStore = Future<SecretStore> Function();

/// Behavior every backend shares (spec secret-store, SS2).
void secretStoreContract(
  String name,
  CreateSecretStore create, {
  ReopenSecretStore? reopen,
}) {
  group('SecretStore contract: $name', () {
    late SecretStore store;
    setUp(() async => store = await create());

    test('a missing password reads as null', () async {
      expect(await store.readPassword('r1'), isNull);
    });

    test('write then read returns the password', () async {
      await store.writePassword('r1', 'hunter2');
      expect(await store.readPassword('r1'), 'hunter2');
    });

    test('write replaces the old password', () async {
      await store.writePassword('r1', 'one');
      await store.writePassword('r1', 'two');
      expect(await store.readPassword('r1'), 'two');
    });

    test('IDs do not see each other', () async {
      await store.writePassword('a', 'pa');
      await store.writePassword('b', 'pb');
      expect(await store.readPassword('a'), 'pa');
      expect(await store.readPassword('b'), 'pb');
      await store.deletePassword('a');
      expect(await store.readPassword('a'), isNull);
      expect(await store.readPassword('b'), 'pb');
    });

    test('delete of an unknown ID does nothing', () async {
      await store.deletePassword('never-written');
      await store.writePassword('x', 'y');
      await store.deletePassword('never-written');
      expect(await store.readPassword('x'), 'y');
    });

    test('delete twice is fine and read is null afterwards', () async {
      await store.writePassword('r1', 'p');
      await store.deletePassword('r1');
      await store.deletePassword('r1');
      expect(await store.readPassword('r1'), isNull);
    });

    final Map<String, String> passwords = <String, String>{
      'empty': '',
      'spaces kept': '  a b  ',
      'newline': 'line1\nline2\r\n',
      'unicode': 'pässwörd-日本語',
      'outside the BMP': 'p\u{1F512}q',
      'quotes and slashes':
          r'"\/\\'
          "'"
          '',
      'looks like json': '{"entries":{"x":"y"}}',
      '4096 units': List<String>.filled(4096, 'x').join(),
    };
    passwords.forEach((String label, String pw) {
      test('password is returned exactly: $label', () async {
        await store.writePassword('r1', pw);
        expect(await store.readPassword('r1'), pw);
      });
    });

    for (final String id in <String>[
      'with space',
      'a/b',
      'ünï-ID',
      '3f2504e0-4f89-11d3-9a0c-0305e82c3301',
      'x' * 200,
    ]) {
      test('opaque ID works: ${id.length > 20 ? 'long ID' : id}', () async {
        await store.writePassword(id, 'pw-$id');
        expect(await store.readPassword(id), 'pw-$id');
        await store.deletePassword(id);
        expect(await store.readPassword(id), isNull);
      });
    }

    test('concurrent writes to different IDs all land', () async {
      await Future.wait(<Future<void>>[
        for (int i = 0; i < 10; i++) store.writePassword('id$i', 'pw$i'),
      ]);
      for (int i = 0; i < 10; i++) {
        expect(await store.readPassword('id$i'), 'pw$i');
      }
    });

    test('concurrent writes to one ID: the last started wins', () async {
      await Future.wait(<Future<void>>[
        for (int i = 0; i < 10; i++) store.writePassword('same', 'pw$i'),
      ]);
      expect(await store.readPassword('same'), 'pw9');
    });

    test('write, delete and read started together run in order', () async {
      final Future<void> w = store.writePassword('r', 'p');
      final Future<void> d = store.deletePassword('r');
      final Future<String?> r1 = store.readPassword('r');
      final Future<void> w2 = store.writePassword('r', 'q');
      final Future<String?> r2 = store.readPassword('r');
      await Future.wait(<Future<Object?>>[w, d, w2]);
      expect(await r1, isNull);
      expect(await r2, 'q');
    });

    if (reopen != null) {
      test('a new instance reads what the old one wrote', () async {
        await store.writePassword('r1', 'kept');
        await store.writePassword('r2', 'gone');
        await store.deletePassword('r2');
        final SecretStore again = await reopen();
        expect(await again.readPassword('r1'), 'kept');
        expect(await again.readPassword('r2'), isNull);
      });
    }
  });
}
