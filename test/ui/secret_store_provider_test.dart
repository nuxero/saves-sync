import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/secret_store.dart';
import 'package:save_sync/ui/providers.dart';

import '../fakes/fake_secret_store.dart';

class _Reader extends ConsumerWidget {
  const _Reader();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final SecretStore s = ref.watch(secretStoreProvider);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Text('backend: ${s.backend.name}'),
    );
  }
}

void main() {
  testWidgets('a widget reads the store through the provider', (
    WidgetTester tester,
  ) async {
    final FakeSecretStore fake = FakeSecretStore()
      ..backend = SecretBackend.encryptedFile;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [secretStoreProvider.overrideWithValue(fake)],
        child: const _Reader(),
      ),
    );
    expect(find.text('backend: encryptedFile'), findsOneWidget);
  });

  test('without an override the provider says it was not wired', () {
    final ProviderContainer c = ProviderContainer();
    addTearDown(c.dispose);
    expect(() => c.read(secretStoreProvider), throwsA(anything));
  });
}
