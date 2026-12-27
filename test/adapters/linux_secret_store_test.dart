import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/encrypted_file_secret_store.dart';
import 'package:save_sync/adapters/linux_secret_store.dart';
import 'package:save_sync/adapters/secret_service_store.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/secret_exception.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/fake_secret_service.dart';
import '../fakes/secret_store_contract.dart';

/// A file store whose deletes can be made to fail (W1 removal failure).
class _FlakyFile extends EncryptedFileSecretStore {
  _FlakyFile(super.dir);
  bool failDelete = false;

  @override
  Future<void> deletePassword(String remoteId) async {
    if (failDelete) throw const SecretStoreFailure();
    return super.deletePassword(remoteId);
  }
}

String _schemaItemFor(FakeSecretService f, String id) {
  for (final MapEntry<String, FakeItem> e in f.items.entries) {
    if (e.value.attributes['remote-id'] == id &&
        e.value.attributes['xdg:schema'] == secretSchema) {
      return utf8.decode(e.value.secret);
    }
  }
  return '';
}

bool _inKeyring(FakeSecretService f, String id) => f.items.values.any(
  (FakeItem i) =>
      i.attributes['remote-id'] == id &&
      i.attributes['xdg:schema'] == secretSchema,
);

void main() {
  late Directory dir;
  late FakeSecretService fake;
  late InMemoryOperationLog log;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('linuxsecrets_');
    fake = await FakeSecretService.start();
    log = InMemoryOperationLog();
  });
  tearDown(() async {
    await fake.stop();
    dir.deleteSync(recursive: true);
  });

  LinuxSecretStore make({EncryptedFileSecretStore? file}) => LinuxSecretStore(
    dir,
    log: log,
    file: file,
    keyring: SecretServiceStore(
      connect: fake.connect,
      stateTtl: Duration.zero,
      promptTimeout: const Duration(milliseconds: 200),
      callTimeout: const Duration(seconds: 2),
    ),
  );

  EncryptedFileSecretStore fileOnly() => EncryptedFileSecretStore(dir);

  Future<Set<String>> fileIds() => fileOnly().ids();

  Future<void> goMissing() => fake.disappear();
  void goLocked() {
    fake.locked = true;
    fake.unlockBehavior = UnlockBehavior.promptDismiss;
  }

  Future<List<String>> logOps() async =>
      (await log.read()).map((LogEntry e) => e.operation).toList();

  group('contract', () {
    Directory? lastDir;
    FakeSecretService? lastFake;
    secretStoreContract(
      'LinuxSecretStore with a keyring',
      () async {
        lastDir = Directory.systemTemp.createTempSync('lss_');
        lastFake = await FakeSecretService.start();
        addTearDown(() async {
          await lastFake!.stop();
          lastDir!.deleteSync(recursive: true);
        });
        return LinuxSecretStore(
          lastDir!,
          keyring: SecretServiceStore(connect: lastFake!.connect),
        );
      },
      reopen: () async => LinuxSecretStore(
        lastDir!,
        keyring: SecretServiceStore(connect: lastFake!.connect),
      ),
    );

    Directory? noBusDir;
    secretStoreContract(
      'LinuxSecretStore with no session bus',
      () async {
        noBusDir = Directory.systemTemp.createTempSync('lss_nobus_');
        addTearDown(() => noBusDir!.deleteSync(recursive: true));
        final LinuxSecretStore s = LinuxSecretStore(
          noBusDir!,
          keyring: SecretServiceStore(
            connect: () => DBusClient(
              DBusAddress.unix(path: p.join(noBusDir!.path, 'no-bus')),
            ),
          ),
        );
        await s.initialize();
        return s;
      },
      reopen: () async => LinuxSecretStore(
        noBusDir!,
        keyring: SecretServiceStore(
          connect: () => DBusClient(
            DBusAddress.unix(path: p.join(noBusDir!.path, 'no-bus')),
          ),
        ),
      ),
    );
  });

  group('initialize and backend', () {
    test('available gives libsecret, and the change is logged', () async {
      final LinuxSecretStore s = make();
      expect(s.backend, SecretBackend.encryptedFile);
      await s.initialize();
      expect(s.backend, SecretBackend.libsecret);
      expect(await logOps(), contains('secrets.backend_changed'));
      final LogEntry e = (await log.read()).firstWhere(
        (LogEntry e) => e.operation == 'secrets.backend_changed',
      );
      expect(e.fields, <String, String>{'backend': 'libsecret'});
    });

    test('missing keeps encryptedFile and logs nothing', () async {
      await goMissing();
      final LinuxSecretStore s = make();
      await s.initialize();
      expect(s.backend, SecretBackend.encryptedFile);
      expect(await logOps(), isNot(contains('secrets.backend_changed')));
    });

    test('initialize never prompts', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptAccept;
      final LinuxSecretStore s = make();
      await s.initialize();
      expect(fake.unlockCalls, 0);
      expect(s.backend, SecretBackend.encryptedFile);
    });

    test('S1: backend follows the keyring between calls', () async {
      final LinuxSecretStore s = make();
      await s.initialize();
      expect(s.backend, SecretBackend.libsecret);
      await goMissing();
      await s.writePassword('r', 'p');
      expect(s.backend, SecretBackend.encryptedFile);
      await fake.appear();
      await s.readPassword('r');
      expect(s.backend, SecretBackend.libsecret);
      final List<String> changes = (await log.read())
          .where((LogEntry e) => e.operation == 'secrets.backend_changed')
          .map((LogEntry e) => e.fields['backend']!)
          .toList()
          .reversed
          .toList();
      expect(changes, <String>['libsecret', 'encryptedFile', 'libsecret']);
    });
  });

  group('writes', () {
    test('W1: keyring write, index entry, file entry removed', () async {
      await goMissing();
      final LinuxSecretStore early = make();
      await early.writePassword('r', 'from-file');
      expect(await fileIds(), {'r'});
      await fake.appear();
      // Same ID written again once the keyring is back.
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'new');
      expect(_schemaItemFor(fake, 'r'), 'new');
      expect(await fileOnly().readPassword('r'), isNull);
      expect(s.backend, SecretBackend.libsecret);
      expect(File(p.join(dir.path, 'secrets.index')).existsSync(), isTrue);
    });

    test(
      'W2: a failing keyring write falls back to the file, no error',
      () async {
        fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
        final LinuxSecretStore s = make();
        await s.writePassword('r', 'pw');
        expect(await fileOnly().readPassword('r'), 'pw');
        expect(s.backend, SecretBackend.encryptedFile);
        expect(await s.readPassword('r'), 'pw');
      },
    );

    test('W2: a read-back that differs falls back to the file', () async {
      fake.corruptStoredSecret = true;
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'pw');
      expect(await fileOnly().readPassword('r'), 'pw');
      expect(await s.readPassword('r'), 'pw');
    });

    test('W1: a failed removal from the file is an error', () async {
      await goMissing();
      final _FlakyFile file = _FlakyFile(dir);
      await make(file: file).writePassword('r', 'old');
      await fake.appear();
      // _move would take the entry; make the file refuse deletes first.
      file.failDelete = true;
      final LinuxSecretStore s = make(file: file);
      await expectLater(
        s.writePassword('r', 'new'),
        throwsA(isA<SecretStoreFailure>()),
      );
    });

    test('W3: missing keyring writes to the file only', () async {
      await goMissing();
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'pw');
      expect(await fileOnly().readPassword('r'), 'pw');
      expect(fake.items, isEmpty);
    });

    test('W3: locked keyring writes to the file only', () async {
      goLocked();
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'pw');
      expect(await fileOnly().readPassword('r'), 'pw');
      expect(fake.items, isEmpty);
      expect(s.backend, SecretBackend.encryptedFile);
    });
  });

  group('reads', () {
    test('R1: the file wins over a stale keyring item', () async {
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'in-keyring');
      // Game Mode: the keyring is out of reach, the password is changed.
      await goMissing();
      await s.writePassword('r', 'changed-in-file');
      await fake.appear();
      fake.locked = true; // and still locked: no move possible
      fake.unlockBehavior = UnlockBehavior.promptDismiss;
      expect(await make().readPassword('r'), 'changed-in-file');
    });

    test('R2: no file entry reads from the keyring', () async {
      await make().writePassword('r', 'kr');
      expect(await make().readPassword('r'), 'kr');
      expect(await make().readPassword('other'), isNull);
    });

    test(
      'R3: in the index and keyring locked throws SecretStoreLocked',
      () async {
        await make().writePassword('r', 'kr');
        goLocked();
        await expectLater(
          make().readPassword('r'),
          throwsA(isA<SecretStoreLocked>()),
        );
      },
    );

    test(
      'R4: in the index and keyring missing throws SecretStoreUnavailable',
      () async {
        await make().writePassword('r', 'kr');
        await goMissing();
        await expectLater(
          make().readPassword('r'),
          throwsA(isA<SecretStoreUnavailable>()),
        );
      },
    );

    test('R5: not in the index and keyring unreachable reads null', () async {
      await make().writePassword('r', 'kr');
      await goMissing();
      expect(await make().readPassword('never-stored'), isNull);
      fake.locked = true;
      await fake.appear();
      fake.unlockBehavior = UnlockBehavior.promptDismiss;
      expect(await make().readPassword('never-stored'), isNull);
    });
  });

  group('deletes', () {
    test('D1: removes file entry, index entry and keyring item', () async {
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'kr');
      await s.deletePassword('r');
      expect(_inKeyring(fake, 'r'), isFalse);
      expect(await s.readPassword('r'), isNull);
      expect(File(p.join(dir.path, 'secrets.index')).existsSync(), isFalse);
    });

    test(
      'D2: unreachable keyring, delete succeeds and the item goes later',
      () async {
        final LinuxSecretStore s = make();
        await s.writePassword('r', 'kr');
        await goMissing();
        await s.deletePassword('r'); // does not throw
        expect(await s.readPassword('r'), isNull);
        expect(_inKeyring(fake, 'r'), isTrue, reason: 'orphan for now');
        await fake.appear();
        // Back again: the pending delete runs before anything is read.
        expect(await s.readPassword('r'), isNull);
        expect(_inKeyring(fake, 'r'), isFalse);
        expect(File(p.join(dir.path, 'secrets.index')).existsSync(), isFalse);
      },
    );

    test('D2: a write after an unreachable delete is not lost to the pending delete', () async {
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'old');
      await goMissing();
      await s.deletePassword('r');
      await s.writePassword('r', 'fresh'); // goes to the file
      await fake.appear();
      expect(await s.readPassword('r'), 'fresh');
      expect(
        _schemaItemFor(fake, 'r'),
        'fresh',
        reason: 'moved after the delete',
      );
    });

    test(
      'delete of an unknown ID with the keyring away does nothing harmful',
      () async {
        await goMissing();
        await make().deletePassword('never');
        expect(await make().readPassword('never'), isNull);
      },
    );
  });

  group('moves', () {
    test('M1: file entries move to the keyring at initialize', () async {
      await goMissing();
      final LinuxSecretStore early = make();
      await early.writePassword('a', 'pa');
      await early.writePassword('b', 'pb');
      await fake.appear();
      final LinuxSecretStore s = make();
      await s.initialize();
      expect(_schemaItemFor(fake, 'a'), 'pa');
      expect(_schemaItemFor(fake, 'b'), 'pb');
      expect(await s.readPassword('a'), 'pa');
      expect(await logOps(), contains('secrets.moved'));
    });

    test('M3: the files are deleted when nothing is left', () async {
      await goMissing();
      await make().writePassword('a', 'pa');
      await fake.appear();
      await make().initialize();
      expect(File(p.join(dir.path, 'secrets.enc')).existsSync(), isFalse);
      expect(File(p.join(dir.path, 'secrets.key')).existsSync(), isFalse);
    });

    test('M1: a move also runs before a later operation', () async {
      await goMissing();
      final LinuxSecretStore s = make();
      await s.writePassword('a', 'pa');
      await fake.appear();
      expect(await s.readPassword('a'), 'pa');
      expect(_schemaItemFor(fake, 'a'), 'pa');
      expect(File(p.join(dir.path, 'secrets.enc')).existsSync(), isFalse);
    });

    test(
      'M2: an entry that cannot move stays in the file and is retried',
      () async {
        await goMissing();
        await make().writePassword('a', 'pa');
        await fake.appear();
        fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
        final LinuxSecretStore s = make();
        await s.initialize();
        expect(await fileIds(), {'a'});
        expect(await s.readPassword('a'), 'pa');
        fake.failItemCallsWith = null;
        await s.initialize();
        expect(await fileIds(), isEmpty);
        expect(_schemaItemFor(fake, 'a'), 'pa');
      },
    );

    test(
      'a password changed in Game Mode replaces the older keyring item',
      () async {
        final LinuxSecretStore s = make();
        await s.writePassword('r', 'desktop-password');
        await goMissing();
        await s.writePassword('r', 'game-mode-password');
        await fake.appear();
        await s.initialize();
        expect(_schemaItemFor(fake, 'r'), 'game-mode-password');
        expect(await s.readPassword('r'), 'game-mode-password');
      },
    );

    test('nothing is ever copied from the keyring into the file', () async {
      final LinuxSecretStore s = make();
      await s.writePassword('r', 'kr');
      await goMissing();
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreUnavailable>()),
      );
      expect(File(p.join(dir.path, 'secrets.enc')).existsSync(), isFalse);
      await s.writePassword('other', 'o'); // file now exists, only for "other"
      expect(await fileIds(), {'other'});
    });

    test(
      'a keyring that appears after a locked start still gets the move',
      () async {
        goLocked();
        final LinuxSecretStore s = make();
        await s.writePassword('a', 'pa');
        expect(await fileIds(), {'a'});
        fake.locked = false;
        expect(await s.readPassword('a'), 'pa');
        expect(_schemaItemFor(fake, 'a'), 'pa');
      },
    );
  });

  group('review follow-ups', () {
    test(
      'a keyring that locks during the start-up move leaves the file backend',
      () async {
        await goMissing();
        await make().writePassword('a', 'pa');
        await fake.appear();
        fake.createItemLocks =
            true; // check says available, then the write is refused
        final LinuxSecretStore s = make();
        await s.initialize();
        expect(s.backend, SecretBackend.encryptedFile);
        expect(await fileIds(), {'a'}, reason: 'nothing was lost');
        expect(fake.promptCalls, 0);
      },
    );

    test(
      'a delete that needs a prompt stays pending and the item goes later',
      () async {
        final LinuxSecretStore s = make();
        await s.writePassword('r', 'kr');
        fake.deleteWantsPrompt = true;
        await s.deletePassword('r'); // does not throw
        expect(await s.readPassword('r'), isNull);
        expect(_inKeyring(fake, 'r'), isTrue);
        fake.deleteWantsPrompt = false;
        expect(await s.readPassword('r'), isNull);
        expect(_inKeyring(fake, 'r'), isFalse);
      },
    );

    test(
      'an unreadable file is reported even when the keyring has a value',
      () async {
        await goMissing();
        await make().writePassword('r', 'newer-in-file');
        await fake.appear();
        // An older password sits in the keyring.
        await fake.addForeignItem(<String, String>{
          'xdg:schema': secretSchema,
          'remote-id': 'r',
        }, 'older');
        File(p.join(dir.path, 'secrets.key')).deleteSync();
        await expectLater(
          make().readPassword('r'),
          throwsA(isA<SecretUnreadable>()),
        );
      },
    );

    test(
      'a write sets an unreadable file aside, so its stale entry cannot return',
      () async {
        await goMissing();
        await make().writePassword('r', 'old-in-file');
        final List<int> key = File(p.join(dir.path, 'secrets.key'))
            .readAsBytesSync();
        File(p.join(dir.path, 'secrets.key')).deleteSync();
        await fake.appear();
        final LinuxSecretStore s = make();
        await s.writePassword('r', 'new');
        expect(File(p.join(dir.path, 'secrets.enc')).existsSync(), isFalse);
        expect(
          File(p.join(dir.path, 'secrets.enc.unreadable')).existsSync(),
          isTrue,
        );
        // The old key comes back. The set-aside file is not read.
        File(p.join(dir.path, 'secrets.key')).writeAsBytesSync(key);
        expect(await make().readPassword('r'), 'new');
      },
    );

    test('a delete sets an unreadable file aside too', () async {
      await goMissing();
      await make().writePassword('r', 'old-in-file');
      File(p.join(dir.path, 'secrets.key')).deleteSync();
      await fake.appear();
      final LinuxSecretStore s = make();
      await s.deletePassword('r');
      expect(File(p.join(dir.path, 'secrets.enc')).existsSync(), isFalse);
      expect(await s.readPassword('r'), isNull);
    });

    test(
      'an index that cannot be read is an error, not an empty index',
      () async {
        await make().writePassword('r', 'kr');
        final bool isRoot =
            Process.runSync('id', <String>['-u']).stdout.toString().trim() ==
            '0';
        if (isRoot) {
          markTestSkipped('running as root: file modes are ignored');
          return;
        }
        Process.runSync('chmod', <String>[
          '000',
          p.join(dir.path, 'secrets.index'),
        ]);
        await goMissing();
        await expectLater(
          make().readPassword('r'),
          throwsA(isA<SecretStoreFailure>()),
        );
        Process.runSync('chmod', <String>[
          '600',
          p.join(dir.path, 'secrets.index'),
        ]);
      },
    );

    test('a damaged index reads as empty (documented fallback)', () async {
      await make().writePassword('r', 'kr');
      File(p.join(dir.path, 'secrets.index')).writeAsStringSync('{ not json');
      expect(await make().readPassword('r'), 'kr');
    });
  });

  group('edge cases', () {
    test(
      'a lost index with an available keyring still reads the item',
      () async {
        await make().writePassword('r', 'kr');
        File(p.join(dir.path, 'secrets.index')).deleteSync();
        expect(await make().readPassword('r'), 'kr');
      },
    );

    test('an unreadable file with the ID absent from the keyring throws Unreadable', () async {
      await goMissing();
      await make().writePassword('r', 'pw');
      File(p.join(dir.path, 'secrets.key')).deleteSync();
      await expectLater(
        make().readPassword('r'),
        throwsA(isA<SecretUnreadable>()),
      );
      await fake.appear();
      await expectLater(
        make().readPassword('r'),
        throwsA(isA<SecretUnreadable>()),
      );
    });

    test('concurrent operations during a move stay consistent', () async {
      await goMissing();
      final LinuxSecretStore early = make();
      for (int i = 0; i < 5; i++) {
        await early.writePassword('id$i', 'pw$i');
      }
      await fake.appear();
      final LinuxSecretStore s = make();
      final List<Future<Object?>> all = <Future<Object?>>[
        s.initialize(),
        for (int i = 0; i < 5; i++) s.readPassword('id$i'),
        s.writePassword('id9', 'pw9'),
        s.deletePassword('id0'),
        s.readPassword('id0'),
      ];
      final List<Object?> r = await Future.wait(all);
      expect(r.sublist(1, 6), <String?>['pw0', 'pw1', 'pw2', 'pw3', 'pw4']);
      expect(r.last, isNull);
      expect(await s.readPassword('id9'), 'pw9');
      expect(await s.readPassword('id3'), 'pw3');
    });
  });
}
