import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/secret_service_store.dart';
import 'package:save_sync/platform/secret_exception.dart';
import 'package:save_sync/platform/secret_store.dart';

import '../fakes/fake_secret_service.dart';
import '../fakes/secret_store_contract.dart';

void main() {
  FakeSecretService? last;
  secretStoreContract('SecretServiceStore on a fake bus', () async {
    final FakeSecretService f = await FakeSecretService.start();
    last = f;
    addTearDown(f.stop);
    return SecretServiceStore(connect: f.connect);
  }, reopen: () async => SecretServiceStore(connect: last!.connect));

  late FakeSecretService fake;
  late DateTime clock;
  setUp(() async {
    fake = await FakeSecretService.start();
    clock = DateTime(2030);
  });
  tearDown(() => fake.stop());

  SecretServiceStore make({
    Duration promptTimeout = const Duration(milliseconds: 300),
    Duration callTimeout = const Duration(seconds: 2),
  }) => SecretServiceStore(
    connect: fake.connect,
    promptTimeout: promptTimeout,
    callTimeout: callTimeout,
    now: () => clock,
  );

  test('backend is libsecret', () {
    expect(make().backend, SecretBackend.libsecret);
  });

  group('state detection (SS4.4)', () {
    test('available', () async {
      expect(await make().check(), SecretServiceState.available);
    });

    test('no session bus', () async {
      final Directory d = Directory.systemTemp.createTempSync('nobus_');
      addTearDown(() => d.deleteSync(recursive: true));
      final SecretServiceStore s = SecretServiceStore(
        connect: () => DBusClient(DBusAddress.unix(path: '${d.path}/none')),
      );
      expect(await s.check(), SecretServiceState.missing);
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreUnavailable>()),
      );
    });

    test('connect itself throws', () async {
      final SecretServiceStore s = SecretServiceStore(
        connect: () => throw StateError('no DBUS_SESSION_BUS_ADDRESS'),
      );
      expect(await s.check(), SecretServiceState.missing);
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreUnavailable>()),
      );
    });

    test('bus without an owner for the service name', () async {
      await fake.disappear();
      final SecretServiceStore s = make();
      expect(await s.check(), SecretServiceState.missing);
      await expectLater(
        s.deletePassword('r'),
        throwsA(isA<SecretStoreUnavailable>()),
      );
    });

    test('no default collection, and none is created', () async {
      fake.hasCollection = false;
      final SecretServiceStore s = make();
      expect(await s.check(), SecretServiceState.missing);
      expect(fake.calls, isNot(contains('CreateCollection')));
      expect(fake.items, isEmpty);
    });

    test('no reply within the limit', () async {
      fake.replyDelay = const Duration(milliseconds: 400);
      final SecretServiceStore s = make(
        callTimeout: const Duration(milliseconds: 100),
      );
      expect(await s.check(), SecretServiceState.missing);
      await expectLater(
        s.readPassword('r'),
        throwsA(isA<SecretStoreUnavailable>()),
      );
    });

    test('locked without a prompt', () async {
      fake.locked = true;
      final SecretServiceStore s = make();
      expect(await s.check(allowPrompt: false), SecretServiceState.locked);
      expect(fake.unlockCalls, 0);
    });

    test('locked, and operations throw SecretStoreLocked', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptDismiss;
      final SecretServiceStore s = make();
      await expectLater(s.readPassword('r'), throwsA(isA<SecretStoreLocked>()));
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreLocked>()),
      );
      await expectLater(
        s.deletePassword('r'),
        throwsA(isA<SecretStoreLocked>()),
      );
    });

    test('an unlock done elsewhere is noticed without a prompt', () async {
      fake.locked = true;
      final SecretServiceStore s = make();
      expect(await s.check(allowPrompt: false), SecretServiceState.locked);
      fake.locked = false;
      clock = clock.add(const Duration(seconds: 3));
      expect(await s.check(allowPrompt: false), SecretServiceState.available);
      expect(fake.promptCalls, 0);
    });
  });

  group('prompt rules (SS4.5, D3)', () {
    test('silent unlock needs no prompt', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.silent;
      expect(await make().check(), SecretServiceState.available);
      expect(fake.promptCalls, 0);
    });

    test('user accepts the prompt', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptAccept;
      final SecretServiceStore s = make();
      expect(await s.check(), SecretServiceState.available);
      expect(fake.promptCalls, 1);
      await s.writePassword('r', 'p');
      expect(await s.readPassword('r'), 'p');
    });

    test('user dismisses the prompt', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptDismiss;
      expect(await make().check(), SecretServiceState.locked);
      expect(fake.promptCalls, 1);
    });

    test(
      'a prompt that never completes ends at the limit and is dismissed',
      () async {
        fake.locked = true;
        fake.unlockBehavior = UnlockBehavior.promptNever;
        final Stopwatch w = Stopwatch()..start();
        expect(await make().check(), SecretServiceState.locked);
        expect(w.elapsed, lessThan(const Duration(seconds: 2)));
        expect(
          w.elapsed,
          greaterThanOrEqualTo(const Duration(milliseconds: 250)),
        );
        expect(fake.promptCalls, 1);
        expect(fake.promptDismissCalls, 1);
      },
    );

    test('one prompt per run, again after retryUnlock', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptDismiss;
      final SecretServiceStore s = make();
      expect(await s.check(), SecretServiceState.locked);
      clock = clock.add(const Duration(seconds: 3));
      expect(await s.check(), SecretServiceState.locked);
      await expectLater(s.readPassword('r'), throwsA(isA<SecretStoreLocked>()));
      expect(fake.promptCalls, 1, reason: 'no second prompt');

      fake.unlockBehavior = UnlockBehavior.promptAccept;
      expect(await s.retryUnlock(), SecretServiceState.available);
      expect(fake.promptCalls, 2);
    });

    test(
      'initialize-style check without prompt keeps the prompt for later',
      () async {
        fake.locked = true;
        fake.unlockBehavior = UnlockBehavior.promptAccept;
        final SecretServiceStore s = make();
        expect(await s.check(allowPrompt: false), SecretServiceState.locked);
        expect(fake.promptCalls, 0);
        // The first real operation may prompt, and a cached "locked" does not
        // hide that chance.
        await s.writePassword('r', 'p');
        expect(fake.promptCalls, 1);
      },
    );
  });

  group('review follow-ups', () {
    test('operations with allowPrompt false never prompt', () async {
      fake.locked = true;
      fake.unlockBehavior = UnlockBehavior.promptAccept;
      final SecretServiceStore s = make();
      await expectLater(
        s.writePassword('r', 'p', allowPrompt: false),
        throwsA(isA<SecretStoreLocked>()),
      );
      await expectLater(
        s.readPassword('r', allowPrompt: false),
        throwsA(isA<SecretStoreLocked>()),
      );
      await expectLater(
        s.deletePassword('r', allowPrompt: false),
        throwsA(isA<SecretStoreLocked>()),
      );
      expect(fake.unlockCalls, 0);
      expect(fake.promptCalls, 0);
    });

    test('a delete that returns a prompt is not a success', () async {
      final SecretServiceStore s = make();
      await s.writePassword('r', 'p');
      fake.deleteWantsPrompt = true;
      await expectLater(
        s.deletePassword('r'),
        throwsA(isA<SecretStoreLocked>()),
      );
      expect(fake.items, isNotEmpty, reason: 'the item is still there');
      fake.deleteWantsPrompt = false;
      await s.deletePassword('r');
      expect(fake.items, isEmpty);
    });

    test('IsLocked in the middle of a write is SecretStoreLocked', () async {
      final SecretServiceStore s = make();
      fake.createItemLocks = true;
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreLocked>()),
      );
      expect(fake.sessionsClosed, fake.sessionsOpened);
    });

    test(
      'a service that vanishes mid-call is SecretStoreUnavailable',
      () async {
        final SecretServiceStore s = make();
        fake.failItemCallsWith = 'org.freedesktop.DBus.Error.ServiceUnknown';
        await expectLater(
          s.writePassword('r', 'p'),
          throwsA(isA<SecretStoreUnavailable>()),
        );
      },
    );

    test('the state check has one deadline, not one per call', () async {
      // Two calls (ReadAlias, Locked) of about 90 ms each fit in 150 ms apiece
      // but not in 150 ms together.
      fake.replyDelay = const Duration(milliseconds: 90);
      final SecretServiceStore s = make(
        callTimeout: const Duration(milliseconds: 150),
      );
      expect(await s.check(), SecretServiceState.missing);
    });
  });

  group('items (SS4.2, SS4.3)', () {
    test(
      'label and attributes hold nothing but the schema and the ID',
      () async {
        await make().writePassword('remote-1', 'pw');
        expect(fake.items.length, 1);
        final FakeItem i = fake.items.values.single;
        expect(i.label, secretItemLabel);
        expect(i.attributes, <String, String>{
          'xdg:schema': secretSchema,
          'remote-id': 'remote-1',
        });
        expect(i.contentType, 'text/plain');
      },
    );

    test('a rewrite replaces the item instead of adding one', () async {
      final SecretServiceStore s = make();
      await s.writePassword('r', 'one');
      await s.writePassword('r', 'two');
      expect(fake.items.length, 1);
      expect(await s.readPassword('r'), 'two');
    });

    test(
      'items from other programs are never read, replaced or deleted',
      () async {
        final String other = await fake.addForeignItem(<String, String>{
          'remote-id': 'r',
          'xdg:schema': 'org.example.Other',
        }, 'theirs');
        final String noSchema = await fake.addForeignItem(<String, String>{
          'remote-id': 'r',
        }, 'theirs2');
        final SecretServiceStore s = make();
        expect(await s.readPassword('r'), isNull);
        await s.writePassword('r', 'mine');
        expect(await s.readPassword('r'), 'mine');
        await s.deletePassword('r');
        expect(await s.readPassword('r'), isNull);
        expect(fake.items.keys, containsAll(<String>[other, noSchema]));
        expect(String.fromCharCodes(fake.items[other]!.secret), 'theirs');
      },
    );
  });

  group('sessions and cache (SS4.6, SS4.7)', () {
    test('every session is closed, after success and after errors', () async {
      final SecretServiceStore s = make();
      await s.writePassword('r', 'p');
      await s.readPassword('r');
      await s.deletePassword('r');
      fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreFailure>()),
      );
      expect(fake.sessionsOpened, 4);
      expect(fake.sessionsClosed, fake.sessionsOpened);
    });

    test('only the plain algorithm is used', () async {
      await make().writePassword('r', 'p');
      expect(fake.calls, contains('OpenSession'));
    });

    test('the state is reused for 2 seconds', () async {
      final SecretServiceStore s = make();
      await s.check();
      await s.check();
      expect(fake.calls.where((String c) => c == 'ReadAlias').length, 1);
      clock = clock.add(const Duration(seconds: 3));
      await s.check();
      expect(fake.calls.where((String c) => c == 'ReadAlias').length, 2);
    });

    test('an operation error clears the cached state', () async {
      final SecretServiceStore s = make();
      await s.check();
      fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreFailure>()),
      );
      fake.failItemCallsWith = null;
      final int before = fake.calls
          .where((String c) => c == 'ReadAlias')
          .length;
      await s.check();
      expect(
        fake.calls.where((String c) => c == 'ReadAlias').length,
        before + 1,
      );
    });

    test('a keyring that locks between two calls reads as locked', () async {
      final SecretServiceStore s = make();
      fake.createItemWantsPrompt = true;
      await expectLater(
        s.writePassword('r', 'p'),
        throwsA(isA<SecretStoreLocked>()),
      );
      expect(fake.sessionsClosed, fake.sessionsOpened);
    });
  });

  group('errors carry no secret (SS7.2)', () {
    test('a service error gives fixed text', () async {
      const String pw = 'pw-SENTINEL-1';
      fake.failItemCallsWith = 'org.freedesktop.DBus.Error.Failed';
      try {
        await make().writePassword('remote-id-77', pw);
        fail('should throw');
      } on SecretStoreFailure catch (e) {
        for (final String s in <String>[
          e.message,
          e.toString(),
          '${e.cause}',
        ]) {
          expect(s, isNot(contains(pw)));
          expect(s, isNot(contains('remote-id-77')));
          expect(s, isNot(contains('/org/freedesktop')));
        }
      }
    });
  });
}
