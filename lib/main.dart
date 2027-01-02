import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'adapters/folder_services.dart';
import 'adapters/remote_services.dart';
import 'adapters/secret_services.dart';
import 'data/app_dirs.dart';
import 'data/file_operation_journal.dart';
import 'data/file_operation_log.dart';
import 'data/json_config_repository.dart';
import 'domain/models/app_config.dart';
import 'domain/operation_log.dart';
import 'engine/operations.dart';
import 'engine/recovery.dart';
import 'platform/remote_opener.dart';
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
  final FileOperationJournal journal = FileOperationJournal(dir);
  final OperationCoordinator coordinator = OperationCoordinator();
  final AppRemoteOpener opener = AppRemoteOpener(
    folders: folders.access,
    secrets: secrets,
    log: log,
  );
  await log.add(LogLevel.info, 'app.start', 'App started');
  unawaited(_recover(repo, journal, coordinator, opener, log));
  runApp(
    ProviderScope(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(log),
        folderAccessProvider.overrideWithValue(folders.access),
        folderPickerProvider.overrideWithValue(folders.picker),
        secretStoreProvider.overrideWithValue(secrets),
        remoteOpenerProvider.overrideWithValue(opener),
        operationJournalProvider.overrideWithValue(journal),
        operationCoordinatorProvider.overrideWithValue(coordinator),
      ],
      child: const SaveSyncApp(),
    ),
  );
}

/// Cleans up after a push that was killed (spec `push`, PU9). Not awaited:
/// the app does not wait for the network. Never throws.
Future<void> _recover(
  JsonConfigRepository repo,
  FileOperationJournal journal,
  OperationCoordinator coordinator,
  RemoteOpener opener,
  OperationLog log,
) async {
  try {
    final AppConfig config = await repo.load();
    await StartupRecovery(
      journal: journal,
      coordinator: coordinator,
      log: log,
      steps: <RecoveryStep>[
        PushRecovery(opener: opener, config: repo, log: log),
      ],
    ).run(config);
  } catch (e) {
    // A config that cannot be read (too new, for example) is reported by the
    // UI; recovery waits for the next start.
    await log.add(
      LogLevel.warning,
      'recovery',
      'Startup recovery did not run',
      fields: <String, String>{'error': e.runtimeType.toString()},
    );
  }
}
