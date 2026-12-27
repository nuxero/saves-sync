import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/encrypted_file_secret_store.dart';
import 'package:save_sync/adapters/linux_secret_store.dart';
import 'package:save_sync/adapters/secret_service_store.dart';
import 'package:save_sync/data/file_operation_log.dart';
import 'package:save_sync/platform/secret_exception.dart';

import '../fakes/fake_secret_service.dart';

const String sentinel = 'pw-SENTINEL-7f3a';
const String sentinel2 = 'pw-SENTINEL-second-91c';
const String remoteId = 'remote-id-LEAKCHECK';

/// Runs [job] and returns every text an exception from it exposes.
Future<List<String>> _texts(Future<Object?> Function() job) async {
  try {
    await job();
    return <String>[];
  } on SecretStoreException catch (e) {
    return <String>[e.message, e.toString(), '${e.cause}'];
  }
}

void main() {
  test('the password appears nowhere but the keyring item and the caller', () async {
    final Directory dir = Directory.systemTemp.createTempSync('leak_');
    final FakeSecretService fake = await FakeSecretService.start();
    addTearDown(() async {
      await fake.stop();
      dir.deleteSync(recursive: true);
    });
    final FileOperationLog log = FileOperationLog(dir);
    final List<String> exceptionTexts = <String>[];

    LinuxSecretStore linux({String? busPath}) => LinuxSecretStore(
      dir,
      log: log,
      keyring: SecretServiceStore(
        connect: busPath == null
            ? fake.connect
            : () => DBusClient(DBusAddress.unix(path: busPath)),
        stateTtl: Duration.zero,
        promptTimeout: const Duration(milliseconds: 100),
        callTimeout: const Duration(seconds: 2),
      ),
    );

    Future<void> run(Future<Object?> Function() job) async =>
        exceptionTexts.addAll(await _texts(job));

    // 1. Normal use with a keyring, and a keyring failure.
    LinuxSecretStore s = linux();
    await s.initialize();
    await run(() => s.writePassword(remoteId, sentinel));
    await run(() => s.readPassword(remoteId));
    fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
    await run(() => s.writePassword('$remoteId-b', sentinel));
    await run(() => s.readPassword(remoteId));
    fake.failItemCallsWith = null;
    fake.corruptStoredSecret = true;
    await run(() => s.writePassword('$remoteId-c', sentinel));
    fake.corruptStoredSecret = false;
    fake.createItemWantsPrompt = true;
    await run(() => s.writePassword('$remoteId-d', sentinel));
    fake.createItemWantsPrompt = false;

    // 2. Locked and missing keyring, file fallback, errors on read.
    fake.locked = true;
    fake.unlockBehavior = UnlockBehavior.promptDismiss;
    await run(() => s.writePassword('$remoteId-e', sentinel2));
    await run(() => s.readPassword('$remoteId-e'));
    await run(() => s.readPassword(remoteId));
    await fake.disappear();
    await run(() => s.readPassword(remoteId));
    await run(() => s.writePassword('$remoteId-f', sentinel));
    await run(() => s.deletePassword(remoteId));
    final String noBus = p.join(dir.path, 'no-bus');
    s = linux(busPath: noBus);
    await run(() => s.readPassword(remoteId));
    await run(() => s.writePassword('$remoteId-g', sentinel2));

    // 3. Damaged file, then recovery writes.
    await EncryptedFileSecretStore(dir).writePassword('$remoteId-h', sentinel);
    final File key = File(p.join(dir.path, 'secrets.key'));
    key.writeAsBytesSync(List<int>.filled(32, 1));
    await run(() => linux(busPath: noBus).readPassword('$remoteId-h'));
    await run(
      () => linux(busPath: noBus).writePassword('$remoteId-i', sentinel),
    );

    // 4. Keyring back: the moves run.
    await fake.appear();
    fake.locked = false;
    await run(() => linux().initialize());
    await run(() => linux().readPassword('$remoteId-i'));

    // What the keyring holds is where the password belongs. Check it did get
    // there at least once, then look at everything else.
    expect(
      fake.items.values.any((FakeItem i) => utf8.decode(i.secret) == sentinel),
      isTrue,
      reason: 'sanity: the keyring item holds the password',
    );

    final List<String> places = <String>[
      ...exceptionTexts,
      fake.dumpAll(), // label, attributes, paths: everything except the secret
    ];
    for (final FileSystemEntity f in dir.listSync()) {
      if (f is! File) continue;
      final String name = p.basename(f.path);
      final String text = String.fromCharCodes(f.readAsBytesSync());
      places.add(text);
      if (name != 'secrets.index') {
        // IDs are listed in the index by design. Nowhere else.
        expect(text, isNot(contains(remoteId)), reason: name);
      }
    }
    for (final String place in places) {
      expect(place, isNot(contains(sentinel)));
      expect(place, isNot(contains(sentinel2)));
    }
    final String logText = File(p.join(dir.path, 'operations.log'))
        .readAsStringSync();
    expect(logText, isNotEmpty);
    expect(logText, isNot(contains(sentinel)));
    expect(logText, isNot(contains(sentinel2)));
    expect(logText, isNot(contains(remoteId)));
    for (final String t in exceptionTexts) {
      expect(t, isNot(contains(remoteId)));
      expect(t, isNot(contains(dir.path)));
      expect(t, isNot(contains('/org/freedesktop')));
    }
    expect(exceptionTexts, isNotEmpty, reason: 'sanity: some errors happened');
  });
}
