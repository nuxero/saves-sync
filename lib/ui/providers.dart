import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import '../domain/models/device_settings.dart';
import '../domain/operation_journal.dart';
import '../domain/operation_log.dart';
import '../domain/rules/device_name.dart';
import '../platform/folder_access.dart';
import '../engine/operations.dart';
import '../engine/push.dart';
import '../engine/snapshot_listing.dart';
import '../platform/folder_picker.dart';
import '../platform/remote_opener.dart';
import '../platform/secret_store.dart';

/// Overridden in `main.dart` and in tests.
final Provider<ConfigRepository> configRepositoryProvider =
    Provider<ConfigRepository>(
      (Ref ref) => throw UnimplementedError('configRepositoryProvider'),
    );

/// Overridden in `main.dart` and in tests.
final Provider<OperationLog> operationLogProvider = Provider<OperationLog>(
  (Ref ref) => throw UnimplementedError('operationLogProvider'),
);

/// Overridden in `main.dart` (from `createFolderServices`) and in tests.
final Provider<FolderAccess> folderAccessProvider = Provider<FolderAccess>(
  (Ref ref) => throw UnimplementedError('folderAccessProvider'),
);

/// Overridden in `main.dart` and in tests.
final Provider<FolderPicker> folderPickerProvider = Provider<FolderPicker>(
  (Ref ref) => throw UnimplementedError('folderPickerProvider'),
);

/// Overridden in `main.dart` (from `createSecretStore`) and in tests.
final Provider<SecretStore> secretStoreProvider = Provider<SecretStore>(
  (Ref ref) => throw UnimplementedError('secretStoreProvider'),
);

/// Overridden in `main.dart` (with `AppRemoteOpener`) and in tests.
final Provider<RemoteOpener> remoteOpenerProvider = Provider<RemoteOpener>(
  (Ref ref) => throw UnimplementedError('remoteOpenerProvider'),
);

/// The sync engine's listing (spec `snapshot-listing`).
final Provider<SnapshotListing> snapshotListingProvider =
    Provider<SnapshotListing>(
      (Ref ref) => SnapshotListing(
        opener: ref.watch(remoteOpenerProvider),
        log: ref.watch(operationLogProvider),
      ),
    );

/// The snapshots of one game and their details, as they arrive. Leaving the
/// list disposes the provider, which cancels the work. Refresh with
/// `ref.invalidate`, which starts a new listing.
final snapshotListProvider = StreamProvider.autoDispose
    .family<SnapshotListState, String>((Ref ref, String gameId) async* {
      final AppConfig config = await ref.watch(appConfigProvider.future);
      yield* ref.watch(snapshotListingProvider).watch(config, gameId);
    }, retry: (int count, Object error) => null);

/// One per app: the games that are busy, shared by push, pull and restore
/// (spec `push`). `main.dart` overrides it with the instance that startup
/// recovery also uses.
final Provider<OperationCoordinator> operationCoordinatorProvider =
    Provider<OperationCoordinator>((Ref ref) => OperationCoordinator());

/// Overridden in `main.dart` and in tests.
final Provider<OperationJournal> operationJournalProvider =
    Provider<OperationJournal>(
      (Ref ref) => throw UnimplementedError('operationJournalProvider'),
    );

/// Push (spec `push`). The target folder goes in as a `FolderReader`, so the
/// push cannot write to it (R4.10).
final Provider<PushService> pushServiceProvider = Provider<PushService>(
  (Ref ref) => PushService(
    opener: ref.watch(remoteOpenerProvider),
    target: ref.watch(folderAccessProvider),
    config: ref.watch(configRepositoryProvider),
    journal: ref.watch(operationJournalProvider),
    coordinator: ref.watch(operationCoordinatorProvider),
    log: ref.watch(operationLogProvider),
  ),
);

/// The games with an operation running, and which one. Emits the current
/// value first and then each change.
final StreamProvider<Map<String, OperationKind>> busyGamesProvider =
    StreamProvider<Map<String, OperationKind>>((Ref ref) {
      final OperationCoordinator coordinator = ref.watch(
        operationCoordinatorProvider,
      );
      final StreamController<Map<String, OperationKind>> out =
          StreamController<Map<String, OperationKind>>()..add(coordinator.busy);
      final StreamSubscription<Map<String, OperationKind>> sub = coordinator
          .changes
          .listen(out.add);
      ref.onDispose(() {
        unawaited(sub.cancel());
        unawaited(out.close());
      });
      return out.stream;
    });

final AsyncNotifierProvider<AppConfigNotifier, AppConfig> appConfigProvider =
    AsyncNotifierProvider<AppConfigNotifier, AppConfig>(
      AppConfigNotifier.new,
      retry: (int count, Object error) => null,
    );

class AppConfigNotifier extends AsyncNotifier<AppConfig> {
  @override
  Future<AppConfig> build() => ref.read(configRepositoryProvider).load();

  /// Validates and stores the device name (R1.2). Throws [ArgumentError] for
  /// an invalid name and rethrows storage errors.
  Future<void> setDeviceName(String input) async {
    final DeviceNameResult r = validateDeviceName(input);
    if (r is! DeviceNameValid) {
      throw ArgumentError.value(input, 'input', 'invalid device name');
    }
    final AppConfig next = await ref
        .read(configRepositoryProvider)
        .update(
          (AppConfig c) =>
              c.copyWith(device: DeviceSettings(deviceName: r.name)),
        );
    state = AsyncData<AppConfig>(next);
    await ref
        .read(operationLogProvider)
        .add(
          LogLevel.info,
          'settings.deviceName',
          'Device name set',
          fields: <String, String>{'deviceName': r.name},
        );
  }
}
