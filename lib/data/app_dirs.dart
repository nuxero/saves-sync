import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Directory for config and log files. It is the platform's per-app data
/// directory, which survives app updates (R11.4). [override] is for tests.
Future<Directory> resolveAppDataDir({Directory? override}) async {
  final Directory dir = override ?? await getApplicationSupportDirectory();
  if (!dir.existsSync()) dir.createSync(recursive: true);
  return dir;
}
