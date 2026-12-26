import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/config_repository.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/ui/app.dart';
import 'package:save_sync/ui/providers.dart';

class FailingUpdateRepository extends InMemoryConfigRepository {
  @override
  Future<AppConfig> update(AppConfig Function(AppConfig current) change) =>
      Future<AppConfig>.error(Exception('disk full'));
}

/// Holds every update until [release] is called.
class SlowUpdateRepository extends InMemoryConfigRepository {
  final Completer<void> release = Completer<void>();
  SlowUpdateRepository(super.initial);

  @override
  Future<AppConfig> update(AppConfig Function(AppConfig current) change) async {
    await release.future;
    return super.update(change);
  }
}

Future<void> pumpApp(
  WidgetTester tester,
  ConfigRepository repo, [
  InMemoryOperationLog? log,
]) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(log ?? InMemoryOperationLog()),
      ],
      child: const SaveSyncApp(),
    ),
  );
  await tester.pumpAndSettle();
}

final nameField = find.byKey(const Key('deviceNameField'));
final saveFirstRun = find.byKey(const Key('saveDeviceName'));
final saveSettings = find.byKey(const Key('saveSettings'));

bool enabled(WidgetTester t, Finder f) =>
    t.widget<FilledButton>(f).onPressed != null;

AppConfig named(String n) => AppConfig(device: DeviceSettings(deviceName: n));

void main() {
  group('first run', () {
    testWidgets('shows only the name screen: no home, no back, no settings', (
      t,
    ) async {
      await pumpApp(t, InMemoryConfigRepository());
      expect(find.text('Name this device'), findsOneWidget);
      expect(find.byKey(const Key('openSettings')), findsNothing);
      expect(find.byType(BackButton), findsNothing);
      expect(find.text('No games yet.'), findsNothing);
    });

    testWidgets('Continue is disabled while empty and shows no error yet', (
      t,
    ) async {
      await pumpApp(t, InMemoryConfigRepository());
      expect(enabled(t, saveFirstRun), isFalse);
      expect(find.textContaining('Enter a device name'), findsNothing);
    });

    final invalid = <(String, String, String)>[
      ('space', 'my laptop', 'space'),
      ('too long', 'a' * 25, 'at most 24'),
      ('accent', 'café', '"é"'),
      ('underscore', 'a_b', '"_"'),
    ];
    for (final (desc, input, message) in invalid) {
      testWidgets('invalid ($desc) shows a message and disables Continue', (
        t,
      ) async {
        await pumpApp(t, InMemoryConfigRepository());
        await t.enterText(nameField, input);
        await t.pump();
        expect(find.textContaining(message), findsOneWidget);
        expect(enabled(t, saveFirstRun), isFalse);
      });
    }

    testWidgets('clearing the field after typing shows the empty message', (
      t,
    ) async {
      await pumpApp(t, InMemoryConfigRepository());
      await t.enterText(nameField, 'a');
      await t.enterText(nameField, '');
      await t.pump();
      expect(find.text('Enter a device name.'), findsOneWidget);
      expect(enabled(t, saveFirstRun), isFalse);
    });

    testWidgets('uppercase input is shown and saved in lowercase', (t) async {
      final repo = InMemoryConfigRepository();
      await pumpApp(t, repo);
      await t.enterText(nameField, 'HADES-1');
      await t.pump();
      expect(t.widget<TextField>(nameField).controller!.text, 'hades-1');
      expect(enabled(t, saveFirstRun), isTrue);
      await t.tap(saveFirstRun);
      await t.pumpAndSettle();
      expect((await repo.load()).device.deviceName, 'hades-1');
    });

    testWidgets('saving goes to the home screen and logs it', (t) async {
      final repo = InMemoryConfigRepository();
      final log = InMemoryOperationLog();
      await pumpApp(t, repo, log);
      await t.enterText(nameField, 'handheld');
      await t.pump();
      await t.tap(saveFirstRun);
      await t.pumpAndSettle();
      expect(find.text('No games yet.'), findsOneWidget);
      expect(find.text('This device: handheld'), findsOneWidget);
      expect((await log.read()).single.operation, 'settings.deviceName');
    });

    testWidgets('pressing Done on the keyboard saves a valid name', (t) async {
      final repo = InMemoryConfigRepository();
      await pumpApp(t, repo);
      await t.enterText(nameField, 'deck');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      expect((await repo.load()).device.deviceName, 'deck');
    });

    testWidgets('a save failure keeps the name screen and shows a message', (
      t,
    ) async {
      await pumpApp(t, FailingUpdateRepository());
      await t.enterText(nameField, 'deck');
      await t.pump();
      await t.tap(saveFirstRun);
      await t.pumpAndSettle();
      expect(find.text('Name this device'), findsOneWidget);
      expect(find.byKey(const Key('saveError')), findsOneWidget);
      expect(enabled(t, saveFirstRun), isTrue);
    });
  });

  testWidgets('a stored name skips the first-run screen', (t) async {
    await pumpApp(t, InMemoryConfigRepository(named('laptop')));
    expect(find.text('Name this device'), findsNothing);
    expect(find.text('This device: laptop'), findsOneWidget);
  });

  group('settings', () {
    Future<void> openSettings(WidgetTester t) async {
      await t.tap(find.byKey(const Key('openSettings')));
      await t.pumpAndSettle();
    }

    testWidgets('shows the current name; Save is disabled until it changes', (
      t,
    ) async {
      await pumpApp(t, InMemoryConfigRepository(named('laptop')));
      await openSettings(t);
      expect(t.widget<TextField>(nameField).controller!.text, 'laptop');
      expect(enabled(t, saveSettings), isFalse);
      expect(
        find.textContaining('only to snapshots you push from now on'),
        findsOneWidget,
      );
      await t.enterText(nameField, 'laptop2');
      await t.pump();
      expect(enabled(t, saveSettings), isTrue);
      await t.enterText(nameField, 'LAPTOP');
      await t.pump();
      expect(enabled(t, saveSettings), isFalse);
    });

    testWidgets('an invalid name shows the message and disables Save', (
      t,
    ) async {
      await pumpApp(t, InMemoryConfigRepository(named('laptop')));
      await openSettings(t);
      await t.enterText(nameField, 'my laptop');
      await t.pump();
      expect(find.textContaining('space'), findsOneWidget);
      expect(enabled(t, saveSettings), isFalse);
    });

    testWidgets('saving stores the name, returns home and shows it', (t) async {
      final repo = InMemoryConfigRepository(named('laptop'));
      await pumpApp(t, repo);
      await openSettings(t);
      await t.enterText(nameField, 'Steam-Deck');
      await t.pump();
      await t.tap(saveSettings);
      await t.pumpAndSettle();
      expect((await repo.load()).device.deviceName, 'steam-deck');
      expect(find.text('This device: steam-deck'), findsOneWidget);
      expect(
        find.textContaining('Device name changed to "steam-deck"'),
        findsOneWidget,
      );
      expect(find.byType(BackButton), findsNothing);
    });

    testWidgets('a slow save does not close a Settings screen opened later', (
      t,
    ) async {
      final repo = SlowUpdateRepository(named('laptop'));
      await pumpApp(t, repo);
      await openSettings(t);
      await t.enterText(nameField, 'first');
      await t.pump();
      await t.tap(saveSettings);
      await t.pump();
      // Leave while the save runs, then open Settings again and type.
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      await openSettings(t);
      await t.enterText(nameField, 'typing');
      await t.pump();

      repo.release.complete();
      await t.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(t.widget<TextField>(nameField).controller!.text, 'typing');
      expect((await repo.load()).device.deviceName, 'first');
    });

    testWidgets('a save failure keeps the screen open', (t) async {
      final repo = FailingUpdateRepository();
      await repo.save(named('laptop'));
      await pumpApp(t, repo);
      await openSettings(t);
      await t.enterText(nameField, 'other');
      await t.pump();
      await t.tap(saveSettings);
      await t.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);
      expect(find.byKey(const Key('saveError')), findsOneWidget);
    });
  });

  group('load errors', () {
    testWidgets('a config from a newer app shows a message and no retry', (
      t,
    ) async {
      final repo = InMemoryConfigRepository()
        ..loadError = const ConfigTooNewException(9, 1);
      await pumpApp(t, repo);
      expect(find.textContaining('newer version of the app'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(find.text('Name this device'), findsNothing);
    });

    testWidgets('another load error offers a retry that works', (t) async {
      final repo = InMemoryConfigRepository(named('laptop'))
        ..loadError = Exception('io');
      await pumpApp(t, repo);
      expect(find.byKey(const Key('errorMessage')), findsOneWidget);
      repo.loadError = null;
      await t.tap(find.text('Try again'));
      await t.pumpAndSettle();
      expect(find.text('This device: laptop'), findsOneWidget);
    });
  });
}
