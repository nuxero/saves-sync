// Helper process for the multi-process test of the password file: writes
// `<count>` passwords `<who>0..` into the folder, then exits. Pure Dart.
import 'dart:io';

import 'package:save_sync/adapters/encrypted_file_secret_store.dart';

Future<void> main(List<String> args) async {
  final EncryptedFileSecretStore s = EncryptedFileSecretStore(
    Directory(args[0]),
  );
  final String who = args[1];
  final int count = int.parse(args[2]);
  for (int i = 0; i < count; i++) {
    await s.writePassword('$who$i', 'pw-$who$i');
  }
}
