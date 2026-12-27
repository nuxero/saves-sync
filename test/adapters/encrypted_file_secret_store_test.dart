import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/encrypted_file_secret_store.dart';
import 'package:save_sync/adapters/serial_runner.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/secret_exception.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/secret_store_contract.dart';

int _mode(String path) => FileStat.statSync(path).mode & 511;

String? _dartExecutable() {
  final String? root = Platform.environment['FLUTTER_ROOT'];
  if (root != null) {
    final String d = p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', 'dart');
    if (File(d).existsSync()) return d;
  }
  final ProcessResult r = Process.runSync('which', <String>['dart']);
  return r.exitCode == 0 ? r.stdout.toString().trim() : null;
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('secrets_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory? last;
  secretStoreContract('EncryptedFileSecretStore', () async {
    last = Directory.systemTemp.createTempSync('secrets_contract_');
    addTearDown(() => last!.deleteSync(recursive: true));
    return EncryptedFileSecretStore(last!);
  }, reopen: () async => EncryptedFileSecretStore(last!));

  File file(String name) => File(p.join(tmp.path, name));
  List<String> tmpFiles() => tmp
      .listSync()
      .map((FileSystemEntity e) => p.basename(e.path))
      .where((String n) => n.endsWith('.tmp'))
      .toList();

  group('files and modes', () {
    test('key and secrets file are 0600, backend is encryptedFile', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r1', 'pw');
      expect(_mode(file('secrets.enc').path), 384);
      expect(_mode(file('secrets.key').path), 384);
      expect(file('secrets.key').lengthSync(), 32);
      expect(tmpFiles(), isEmpty);
      expect(s.backend, SecretBackend.encryptedFile);
    });

    test('a folder this class creates is 0700', () async {
      final Directory sub = Directory(p.join(tmp.path, 'new', 'data'));
      await EncryptedFileSecretStore(sub).writePassword('r1', 'pw');
      expect(_mode(sub.path), 448);
    });

    test(
      'the temporary file is 0600 and empty before it gets content',
      () async {
        final List<(int, int)> seen = <(int, int)>[];
        final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp)
          ..debugAfterChmod = (File f) async {
            seen.add((_mode(f.path), f.lengthSync()));
          };
        await s.writePassword('r1', 'pw');
        // One for the key, one for the secrets file.
        expect(seen, <(int, int)>[(384, 0), (384, 0)]);
      },
    );

    test('a wider mode is tightened and logged without the content', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(
        tmp,
        log: log,
      );
      await s.writePassword('r1', 'pw-sentinel');
      Process.runSync('chmod', <String>['644', file('secrets.enc').path]);
      Process.runSync('chmod', <String>['664', file('secrets.key').path]);
      expect(await s.readPassword('r1'), 'pw-sentinel');
      expect(_mode(file('secrets.enc').path), 384);
      expect(_mode(file('secrets.key').path), 384);
      final List<LogEntry> fixed = (await log.read())
          .where((LogEntry e) => e.operation == 'secrets.permissions_fixed')
          .toList();
      expect(fixed.length, 2);
      expect(fixed.map((LogEntry e) => e.fields['file']).toSet(), <String>{
        'secrets.enc',
        'secrets.key',
      });
    });

    test('raw bytes hold neither the password nor the ID', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('remote-id-1234', 'pw-SENTINEL-9x');
      await s.writePassword('remote-id-5678', 'pw-OTHER-7y');
      final String raw = String.fromCharCodes(
        file('secrets.enc').readAsBytesSync(),
      );
      for (final String needle in <String>[
        'pw-SENTINEL-9x',
        'pw-OTHER-7y',
        'remote-id',
        'entries',
      ]) {
        expect(raw, isNot(contains(needle)));
      }
    });

    test('every write uses a new nonce', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r', 'same');
      final Uint8List a = file('secrets.enc').readAsBytesSync();
      await s.writePassword('r', 'same');
      final Uint8List b = file('secrets.enc').readAsBytesSync();
      expect(a.sublist(5, 17), isNot(b.sublist(5, 17)));
    });
  });

  group('atomic write', () {
    test('a crash before the rename keeps the old file', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r1', 'old');
      s.debugBeforeRename = (File f) async => throw StateError('crash');
      await expectLater(s.writePassword('r1', 'new'), throwsStateError);
      s.debugBeforeRename = null;
      // A restarted app sees the old content, and the next write works.
      final EncryptedFileSecretStore again = EncryptedFileSecretStore(tmp);
      expect(await again.readPassword('r1'), 'old');
      await again.writePassword('r1', 'newer');
      expect(await again.readPassword('r1'), 'newer');
      expect(tmpFiles(), isEmpty);
    });

    test(
      'a crash while writing the first file leaves no partial secrets',
      () async {
        final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp)
          ..debugBeforeRename = (File f) async => throw StateError('crash');
        await expectLater(s.writePassword('r1', 'x'), throwsStateError);
        expect(file('secrets.enc').existsSync(), isFalse);
        expect(await EncryptedFileSecretStore(tmp).readPassword('r1'), isNull);
      },
    );
  });

  group('unreadable file', () {
    late EncryptedFileSecretStore s;
    setUp(() async {
      s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r1', 'one');
      await s.writePassword('r2', 'two');
    });

    void expectUnreadableThenRecover({String? check}) {
      test(
        'read throws, files untouched, next write recovers${check ?? ''}',
        () async {
          final Uint8List encBefore = file('secrets.enc').readAsBytesSync();
          await expectLater(
            EncryptedFileSecretStore(tmp).readPassword('r1'),
            throwsA(isA<SecretUnreadable>()),
          );
          expect(file('secrets.enc').readAsBytesSync(), encBefore);

          final InMemoryOperationLog log = InMemoryOperationLog();
          final EncryptedFileSecretStore again = EncryptedFileSecretStore(
            tmp,
            log: log,
          );
          await again.writePassword('r3', 'three');
          expect(await again.readPassword('r3'), 'three');
          expect(await again.readPassword('r1'), isNull);
          expect(file('secrets.enc.unreadable').readAsBytesSync(), encBefore);
          expect(
            (await log.read()).any(
              (LogEntry e) => e.operation == 'secrets.unreadable',
            ),
            isTrue,
          );
        },
      );
    }

    test(
      'a delete sets an unreadable file aside, so it cannot come back',
      () async {
        file('secrets.key').writeAsBytesSync(List<int>.filled(32, 9));
        final Uint8List before = file('secrets.enc').readAsBytesSync();
        await EncryptedFileSecretStore(tmp).deletePassword('r1');
        expect(file('secrets.enc').existsSync(), isFalse);
        expect(file('secrets.enc.unreadable').readAsBytesSync(), before);
        expect(await EncryptedFileSecretStore(tmp).readPassword('r2'), isNull);
      },
    );

    group('wrong key', () {
      setUp(
        () => file('secrets.key').writeAsBytesSync(List<int>.filled(32, 7)),
      );
      expectUnreadableThenRecover();
    });
    group('missing key', () {
      setUp(() => file('secrets.key').deleteSync());
      expectUnreadableThenRecover();
    });
    group('short key', () {
      setUp(() => file('secrets.key').writeAsBytesSync(<int>[1, 2, 3]));
      expectUnreadableThenRecover();
    });
    group('bad magic', () {
      setUp(() {
        final Uint8List b = file('secrets.enc').readAsBytesSync();
        b[0] = 0x58;
        file('secrets.enc').writeAsBytesSync(b);
      });
      expectUnreadableThenRecover();
    });
    group('higher version', () {
      setUp(() {
        final Uint8List b = file('secrets.enc').readAsBytesSync();
        b[4] = 2;
        file('secrets.enc').writeAsBytesSync(b);
      });
      expectUnreadableThenRecover();
    });
    group('truncated', () {
      setUp(() {
        final Uint8List b = file('secrets.enc').readAsBytesSync();
        file('secrets.enc').writeAsBytesSync(b.sublist(0, b.length - 5));
      });
      expectUnreadableThenRecover();
    });
    group('tiny file', () {
      setUp(() => file('secrets.enc').writeAsBytesSync(<int>[1, 2]));
      expectUnreadableThenRecover();
    });
    group('tampered ciphertext', () {
      setUp(() {
        final Uint8List b = file('secrets.enc').readAsBytesSync();
        b[20] ^= 1;
        file('secrets.enc').writeAsBytesSync(b);
      });
      expectUnreadableThenRecover();
    });
    group('tampered mac', () {
      setUp(() {
        final Uint8List b = file('secrets.enc').readAsBytesSync();
        b[b.length - 1] ^= 1;
        file('secrets.enc').writeAsBytesSync(b);
      });
      expectUnreadableThenRecover();
    });
  });

  group('file errors become SecretStoreFailure (SS7.2)', () {
    test('a folder that cannot be created', () async {
      final File blocker = file('blocker')..writeAsStringSync('x');
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(
        Directory(p.join(blocker.path, 'sub')),
      );
      await expectLater(
        s.writePassword('r', 'pw-SENTINEL'),
        throwsA(isA<SecretStoreFailure>()),
      );
    });

    test('a damaged file that cannot be set aside', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r', 'one');
      file('secrets.key').writeAsBytesSync(List<int>.filled(32, 3));
      // A non-empty folder in the way makes the rename fail.
      Directory(p.join(tmp.path, 'secrets.enc.unreadable', 'x'))
          .createSync(recursive: true);
      await expectLater(
        s.writePassword('r', 'two'),
        throwsA(isA<SecretStoreFailure>()),
      );
      await expectLater(
        s.deletePassword('r'),
        throwsA(isA<SecretStoreFailure>()),
      );
    });

    // Running as root ignores file modes, so this one needs a normal user (CI).
    final bool isRoot =
        Process.runSync('id', <String>['-u']).stdout.toString().trim() == '0';
    test('a secrets file that cannot be read', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r', 'one');
      Process.runSync('chmod', <String>['000', file('secrets.enc').path]);
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreFailure>()),
      );
      Process.runSync('chmod', <String>['600', file('secrets.enc').path]);
    }, skip: isRoot ? 'running as root' : null);
  });

  group('two app processes (SS5.7)', () {
    // POSIX file locks do not exclude two users inside one process, so this
    // starts real processes (test/tool/secret_writer.dart).
    test('writes from several processes are never lost', () async {
      final String? dart = _dartExecutable();
      if (dart == null) {
        markTestSkipped('no dart executable found');
        return;
      }
      final List<Future<ProcessResult>> runs = <Future<ProcessResult>>[
        for (final String who in <String>['a', 'b', 'c'])
          Process.run(dart, <String>[
            'run',
            'test/tool/secret_writer.dart',
            tmp.path,
            who,
            '8',
          ]),
      ];
      for (final ProcessResult r in await Future.wait(runs)) {
        expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      }
      final EncryptedFileSecretStore c = EncryptedFileSecretStore(tmp);
      for (final String who in <String>['a', 'b', 'c']) {
        for (int i = 0; i < 8; i++) {
          expect(await c.readPassword('$who$i'), 'pw-$who$i', reason: '$who$i');
        }
      }
      expect(tmpFiles(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('temporary files are unique and old ones are cleaned up', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      file('secrets.enc.99-1.tmp').writeAsStringSync('left by a crash');
      final List<String> seen = <String>[];
      s.debugAfterChmod = (File f) async => seen.add(p.basename(f.path));
      await s.writePassword('a', '1');
      await s.writePassword('b', '2');
      expect(seen.toSet().length, seen.length, reason: 'no name is reused');
      expect(tmpFiles(), isEmpty);
    });

    test('the lock file is 0600 and a nested lock does not deadlock', () async {
      final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
      await s.writePassword('r', 'p');
      expect(_mode(file('secrets.lock').path), 384);
      final String got = await s.files.locked(
        () async => (await s.readPassword('r'))!,
      );
      expect(got, 'p');
    });

    test(
      'deleteFilesIfEmpty keeps a password another process just wrote',
      () async {
        final EncryptedFileSecretStore a = EncryptedFileSecretStore(tmp);
        final EncryptedFileSecretStore b = EncryptedFileSecretStore(tmp);
        await a.writePassword('old', 'x');
        await a.deletePassword('old');
        await b.writePassword('fresh', 'kept');
        await a.deleteFilesIfEmpty();
        expect(
          await EncryptedFileSecretStore(tmp).readPassword('fresh'),
          'kept',
        );
      },
    );
  });

  group('helpers for the Linux store', () {
    test(
      'ids lists IDs, deleteFilesIfEmpty removes both files when empty',
      () async {
        final EncryptedFileSecretStore s = EncryptedFileSecretStore(tmp);
        expect(await s.ids(), isEmpty);
        await s.writePassword('a', '1');
        await s.writePassword('b', '2');
        expect(await s.ids(), <String>{'a', 'b'});
        await s.deleteFilesIfEmpty();
        expect(file('secrets.enc').existsSync(), isTrue, reason: 'not empty');
        await s.deletePassword('a');
        await s.deletePassword('b');
        await s.deleteFilesIfEmpty();
        expect(file('secrets.enc').existsSync(), isFalse);
        expect(file('secrets.key').existsSync(), isFalse);
        expect(await s.ids(), isEmpty);
        await s.deleteFilesIfEmpty(); // twice is fine
      },
    );
  });

  group('SerialRunner', () {
    test('runs in order and a failure does not stop later jobs', () async {
      final SerialRunner r = SerialRunner();
      final List<int> order = <int>[];
      final Completer<void> gate = Completer<void>();
      final Future<void> a = r.run(() async {
        await gate.future;
        order.add(1);
      });
      final Future<void> b = r.run(() async => throw StateError('x'));
      final Future<void> c = r.run(() async => order.add(3));
      gate.complete();
      await a;
      await expectLater(b, throwsStateError);
      await c;
      expect(order, <int>[1, 3]);
    });
  });
}
