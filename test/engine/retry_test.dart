import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/retry.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import 'test_support.dart';

void main() {
  late InMemoryOperationLog log;
  late FakeWait wait;
  setUp(() {
    log = InMemoryOperationLog();
    wait = FakeWait();
  });

  test('default policy is 1 s, 2 s, 4 s', () {
    expect(const RetryPolicy().delays, <Duration>[
      const Duration(seconds: 1),
      const Duration(seconds: 2),
      const Duration(seconds: 4),
    ]);
  });

  test('success at once: one call, no wait, no log', () async {
    int calls = 0;
    final int v = await withRetry<int>(
      'op',
      () async => ++calls,
      log: log,
      wait: wait.call,
    );
    expect(v, 1);
    expect(calls, 1);
    expect(wait.delays, isEmpty);
    expect(await log.read(), isEmpty);
  });

  test('a network error then success: one repeat and one log entry', () async {
    int calls = 0;
    final String v = await withRetry<String>(
      'snapshots.list',
      () async {
        if (++calls == 1) {
          throw const StorageNetworkError('secret message https://h/p');
        }
        return 'ok';
      },
      log: log,
      wait: wait.call,
    );
    expect(v, 'ok');
    expect(calls, 2);
    expect(wait.delays, <Duration>[const Duration(seconds: 1)]);
    final List<LogEntry> entries = await log.read();
    expect(entries, hasLength(1));
    expect(entries.single.level, LogLevel.warning);
    expect(entries.single.operation, 'engine.retry');
    expect(entries.single.fields, <String, String>{
      'op': 'snapshots.list',
      'attempt': '2',
      'waitMs': '1000',
      'error': 'StorageNetworkError',
    });
    expect(entries.single.message, isNot(contains('secret')));
    expect(entries.single.fields.values.join(), isNot(contains('https')));
  });

  test(
    '4 network errors: 4 calls, waits 1 s 2 s 4 s, last error rethrown',
    () async {
      int calls = 0;
      final List<StorageNetworkError> thrown = <StorageNetworkError>[];
      Object? caught;
      StackTrace? trace;
      try {
        await withRetry<void>(
          'op',
          () async {
            final StorageNetworkError e = StorageNetworkError('try ${++calls}');
            thrown.add(e);
            throw e;
          },
          log: log,
          wait: wait.call,
        );
      } catch (e, st) {
        caught = e;
        trace = st;
      }
      expect(calls, 4);
      expect(wait.delays, <Duration>[
        const Duration(seconds: 1),
        const Duration(seconds: 2),
        const Duration(seconds: 4),
      ]);
      expect(caught, same(thrown.last));
      expect(trace.toString(), contains('retry_test.dart'));
      final List<LogEntry> entries = (await log.read()).reversed.toList();
      expect(entries.map((LogEntry e) => e.fields['attempt']), <String?>[
        '2',
        '3',
        '4',
      ]);
      expect(entries.map((LogEntry e) => e.fields['waitMs']), <String?>[
        '1000',
        '2000',
        '4000',
      ]);
    },
  );

  final List<(String, Object)> notRetried = <(String, Object)>[
    ('StorageNotFound', const StorageNotFound('x')),
    ('StorageAlreadyExists', const StorageAlreadyExists('x')),
    ('StorageAccessLost', const StorageAccessLost('x')),
    ('StorageAuthFailed', const StorageAuthFailed('x')),
    (
      'StorageTrustRequired',
      const StorageTrustRequired(
        'x',
        problem: TrustProblem.plainHttpNotConfirmed,
      ),
    ),
    ('StorageCancelled', const StorageCancelled()),
    ('StorageOtherError', const StorageOtherError('x')),
    ('StateError', StateError('x')),
  ];
  for (final (String name, Object error) in notRetried) {
    test('$name is rethrown at once', () async {
      int calls = 0;
      await expectLater(
        withRetry<void>(
          'op',
          () async {
            calls++;
            throw error;
          },
          log: log,
          wait: wait.call,
        ),
        throwsA(same(error)),
      );
      expect(calls, 1);
      expect(wait.delays, isEmpty);
      expect(await log.read(), isEmpty);
    });
  }

  test(
    'cancel during the second wait ends at once with no third call',
    () async {
      final CancelToken cancel = CancelToken();
      final Completer<void> second = Completer<void>();
      int calls = 0;
      int waits = 0;
      Future<void> hangOnSecond(Duration d) {
        waits++;
        if (waits == 2) {
          second.complete();
          return Completer<void>().future; // never ends
        }
        return Future<void>.value();
      }

      final Future<void> f = withRetry<void>(
        'op',
        () async {
          calls++;
          throw const StorageNetworkError('x');
        },
        cancel: cancel,
        log: log,
        wait: hangOnSecond,
      );
      final Future<void> check = expectLater(
        f,
        throwsA(isA<StorageCancelled>()),
      );
      await second.future;
      cancel.cancel();
      await check;
      expect(calls, 2);
    },
  );

  test('cancel before the first call: no call', () async {
    final CancelToken cancel = CancelToken()..cancel();
    int calls = 0;
    await expectLater(
      withRetry<void>(
        'op',
        () async => calls++,
        cancel: cancel,
        wait: wait.call,
      ),
      throwsA(isA<StorageCancelled>()),
    );
    expect(calls, 0);
  });

  test('a cancel while the call runs stops the repeats', () async {
    final CancelToken cancel = CancelToken();
    int calls = 0;
    await expectLater(
      withRetry<void>(
        'op',
        () async {
          calls++;
          cancel.cancel();
          throw const StorageNetworkError('x');
        },
        cancel: cancel,
        wait: wait.call,
      ),
      throwsA(isA<StorageCancelled>()),
    );
    expect(calls, 1);
  });

  test('custom delays set the number of repeats', () async {
    int calls = 0;
    await expectLater(
      withRetry<void>(
        'op',
        () async {
          calls++;
          throw const StorageNetworkError('x');
        },
        policy: const RetryPolicy(
          delays: <Duration>[Duration(milliseconds: 5)],
        ),
        wait: wait.call,
      ),
      throwsA(isA<StorageNetworkError>()),
    );
    expect(calls, 2);
    expect(wait.delays, <Duration>[const Duration(milliseconds: 5)]);
  });

  test('the real wait is the default', () async {
    int calls = 0;
    final int v = await withRetry<int>(
      'op',
      () async {
        if (++calls == 1) throw const StorageNetworkError('x');
        return calls;
      },
      policy: const RetryPolicy(delays: <Duration>[Duration(milliseconds: 1)]),
    );
    expect(v, 2);
  });
}
