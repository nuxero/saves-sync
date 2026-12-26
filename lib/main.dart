import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'data/app_dirs.dart';
import 'data/file_operation_log.dart';
import 'data/json_config_repository.dart';
import 'domain/operation_log.dart';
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
  await log.add(LogLevel.info, 'app.start', 'App started');
  runApp(
    ProviderScope(
      overrides: [
        configRepositoryProvider.overrideWithValue(repo),
        operationLogProvider.overrideWithValue(log),
      ],
      child: const SaveSyncApp(),
    ),
  );
}
