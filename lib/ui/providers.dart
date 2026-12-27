import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/config_repository.dart';
import '../domain/models/app_config.dart';
import '../domain/models/device_settings.dart';
import '../domain/operation_log.dart';
import '../domain/rules/device_name.dart';
import '../platform/folder_access.dart';
import '../platform/folder_picker.dart';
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
