import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'adapters/folder_services.dart';
import 'adapters/remote_services.dart';
import 'adapters/secret_services.dart';
import 'data/app_dirs.dart';
import 'data/file_operation_log.dart';
import 'data/json_config_repository.dart';
import 'domain/operation_log.dart';
import 'platform/secret_store.dart';
import 'ui/app.dart';
import 'ui/providers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final Directory dir = await resolveAppDataDir();
  final FileOperationLog log = FileOperationLog(
    dir,
    // Already redacted by the logger.
    secondarySink: kDebugMode ? (String line) => debugPrint(line) : null,
  );
  final JsonConfigRepository repo = JsonConfigRepository(dir, log: log);
  final FolderServices folders = createFolderServices();
  final SecretStore secrets = await createSecretStore(dir, log);
  await log.add(LogLevel.info, 'app.start', 'App started');
  runApp(
    ProviderScope(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(log),
        folderAccessProvider.overrideWithValue(folders.access),
        folderPickerProvider.overrideWithValue(folders.picker),
        secretStoreProvider.overrideWithValue(secrets),
        remoteOpenerProvider.overrideWithValue(
          AppRemoteOpener(folders: folders.access, secrets: secrets, log: log),
        ),
      ],
      child: const SaveSyncApp(),
    ),
  );
}
