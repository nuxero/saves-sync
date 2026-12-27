import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/secret_exception.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/secret_store_contract.dart';

void main() {
  FakeSecretStore? last;
  secretStoreContract(
    'FakeSecretStore',
    () async => last = FakeSecretStore(),
    reopen: () async => last!,
  );

  test('exception messages are fixed text and name an action', () {
    const List<SecretStoreException> all = <SecretStoreException>[
      SecretStoreLocked(),
      SecretStoreUnavailable(),
      SecretUnreadable(),
      SecretStoreFailure(),
    ];
    for (final SecretStoreException e in all) {
      expect(e.message, isNotEmpty);
      expect(e.toString(), startsWith(e.runtimeType.toString()));
    }
    expect(const SecretUnreadable().message, contains('again'));
  });
}
