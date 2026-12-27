// The file fallback with no Secret Service at all: no session bus, or a bus
// with nothing on it (see the secrets-linux-nokeyring job in ci.yml). Skips on
// a machine that has a keyring, unless REQUIRE_NO_SECRET_SERVICE=1, which makes
// a keyring a failure so a misconfigured job cannot pass silently.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/linux_secret_store.dart';
import 'package:save_sync/adapters/secret_service_store.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/secret_store_contract.dart';

Future<void> main() async {
  final bool require = Platform.environment['REQUIRE_NO_SECRET_SERVICE'] == '1';
  final SecretServiceState state = await SecretServiceStore().check(
    allowPrompt: false,
  );
  final bool none = state == SecretServiceState.missing;

  if (require && !none) {
    test('no Secret Service is expected here', () {
      fail('the Secret Service state is $state');
    });
    return;
  }

  group('file fallback with no Secret Service', () {
    Directory? last;
    secretStoreContract('LinuxSecretStore, real environment', () async {
      last = Directory.systemTemp.createTempSync('real_nokeyring_');
      addTearDown(() => last!.deleteSync(recursive: true));
      final LinuxSecretStore s = LinuxSecretStore(last!);
      await s.initialize();
      return s;
    }, reopen: () async => LinuxSecretStore(last!));

    test('backend is encryptedFile and the files are 0600', () async {
      final Directory d = Directory.systemTemp.createTempSync(
        'real_nokeyring_',
      );
      addTearDown(() => d.deleteSync(recursive: true));
      final LinuxSecretStore s = LinuxSecretStore(d);
      await s.initialize();
      expect(s.backend, SecretBackend.encryptedFile);
      await s.writePassword('r', 'pw');
      expect(s.backend, SecretBackend.encryptedFile);
      for (final String name in <String>['secrets.enc', 'secrets.key']) {
        final int mode = FileStat.statSync(p.join(d.path, name)).mode & 511;
        expect(mode, 384, reason: '$name should be 0600');
      }
      expect(await s.readPassword('r'), 'pw');
    });
  }, skip: none ? null : 'a Secret Service exists on this machine');
}
