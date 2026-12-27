// Runs the SecretStore contract against a real Secret Service on the session
// bus (gnome-keyring in CI, see .github/workflows/ci.yml). On a machine
// without one the tests skip, unless REQUIRE_SECRET_SERVICE=1, which makes a
// missing keyring a failure. Passwords written here are removed afterwards.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/linux_secret_store.dart';
import 'package:save_sync/adapters/secret_service_store.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/prefixed_secret_store.dart';
import '../fakes/secret_store_contract.dart';

String _newPrefix() =>
    'real-${Random.secure().nextInt(1 << 30).toRadixString(16)}-';

Future<void> main() async {
  final bool require = Platform.environment['REQUIRE_SECRET_SERVICE'] == '1';
  final SecretServiceState state = await SecretServiceStore().check(
    allowPrompt: false,
  );
  final String? skip = state == SecretServiceState.available
      ? null
      : 'no unlocked Secret Service on this machine ($state)';

  if (require && skip != null) {
    test('a Secret Service is required here', () => fail(skip));
    return;
  }

  group('real Secret Service', () {
    PrefixedSecretStore? current;
    tearDown(() async {
      await current?.cleanUp();
      current = null;
    });

    secretStoreContract(
      'SecretServiceStore on the real keyring',
      () async =>
          current = PrefixedSecretStore(SecretServiceStore(), _newPrefix()),
      reopen: () async => current!.withInner(SecretServiceStore()),
    );

    Directory? dir;
    secretStoreContract('LinuxSecretStore on the real keyring', () async {
      dir = Directory.systemTemp.createTempSync('real_linux_');
      addTearDown(() => dir!.deleteSync(recursive: true));
      final LinuxSecretStore s = LinuxSecretStore(dir!);
      await s.initialize();
      return current = PrefixedSecretStore(s, _newPrefix());
    }, reopen: () async => current!.withInner(LinuxSecretStore(dir!)));

    test('the backend is libsecret and no file is written', () async {
      final Directory d = Directory.systemTemp.createTempSync('real_linux_');
      addTearDown(() => d.deleteSync(recursive: true));
      final LinuxSecretStore s = LinuxSecretStore(d);
      await s.initialize();
      expect(s.backend, SecretBackend.libsecret);
      final PrefixedSecretStore p = PrefixedSecretStore(s, _newPrefix());
      addTearDown(p.cleanUp);
      await p.writePassword('r', 'pw');
      expect(await p.readPassword('r'), 'pw');
      expect(
        d.listSync().whereType<File>().map((f) => f.path.split('/').last),
        isNot(contains('secrets.enc')),
      );
    });
  }, skip: skip);
}
