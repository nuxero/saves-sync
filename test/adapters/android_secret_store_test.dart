import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/android_secret_store.dart';
import 'package:save_sync/platform/secret_exception.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/fake_secrets_channel.dart';
import '../fakes/secret_store_contract.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  FakeSecretsChannel? fake;
  tearDown(() => fake?.dispose());

  secretStoreContract('AndroidSecretStore over an in-memory channel', () async {
    fake?.dispose();
    fake = FakeSecretsChannel();
    return AndroidSecretStore();
  }, reopen: () async => AndroidSecretStore());

  group('protocol and error mapping', () {
    late FakeSecretsChannel f;
    late AndroidSecretStore s;
    setUp(() {
      f = FakeSecretsChannel();
      s = AndroidSecretStore();
    });
    tearDown(() => f.dispose());

    test('backend is keystore and never changes', () async {
      expect(s.backend, SecretBackend.keystore);
      await s.writePassword('r', 'p');
      expect(s.backend, SecretBackend.keystore);
    });

    test('calls carry the method, the ID and the password', () async {
      await s.writePassword('r', 'p');
      await s.readPassword('r');
      await s.deletePassword('r');
      expect(f.calls.map((MethodCall c) => c.method), <String>[
        'write',
        'read',
        'delete',
      ]);
      expect(f.calls.first.arguments, <String, Object?>{
        'id': 'r',
        'password': 'p',
      });
    });

    test('unreadable entry gives SecretUnreadable, a write recovers', () async {
      await s.writePassword('r', 'old');
      f.unreadable.add('r');
      await expectLater(s.readPassword('r'), throwsA(isA<SecretUnreadable>()));
      await s.writePassword('r', 'new');
      expect(await s.readPassword('r'), 'new');
    });

    test('any other platform error gives SecretStoreFailure', () async {
      f.failWith = PlatformException(code: 'failure', message: 'boom');
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreFailure>()),
      );
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreFailure>()),
      );
      await expectLater(
        s.deletePassword('r'),
        throwsA(isA<SecretStoreFailure>()),
      );
    });

    test('a missing plugin gives SecretStoreFailure', () async {
      f.dispose();
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreFailure>()),
      );
      f = FakeSecretsChannel();
    });

    test(
      'platform text, details, ID and password never reach the exception',
      () async {
        const String pw = 'pw-SENTINEL-4b';
        f.failWith = PlatformException(
          code: 'failure',
          message: 'failed for remote-id-LEAK with $pw',
          details: 'remote-id-LEAK $pw',
        );
        for (final Future<Object?> Function() op
            in <Future<Object?> Function()>[
              () => s.writePassword('remote-id-LEAK', pw),
              () => s.readPassword('remote-id-LEAK'),
            ]) {
          try {
            await op();
            fail('should throw');
          } on SecretStoreException catch (e) {
            for (final String t in <String>[
              e.message,
              e.toString(),
              '${e.cause}',
            ]) {
              expect(t, isNot(contains(pw)));
              expect(t, isNot(contains('remote-id-LEAK')));
            }
          }
        }
        f.failWith = null;
        f.unreadable.add('remote-id-LEAK');
        try {
          await s.readPassword('remote-id-LEAK');
          fail('should throw');
        } on SecretUnreadable catch (e) {
          expect('${e.message}${e.cause}', isNot(contains('remote-id-LEAK')));
        }
      },
    );
  });
}
