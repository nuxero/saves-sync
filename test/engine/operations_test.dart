import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/engine/operations.dart';

void main() {
  group('OperationCoordinator', () {
    test('one operation per game, others are free', () {
      final OperationCoordinator c = OperationCoordinator();
      final OperationLease? a = c.tryBegin('g1', OperationKind.push);
      expect(a, isNotNull);
      expect(c.tryBegin('g1', OperationKind.push), isNull);
      expect(c.tryBegin('g2', OperationKind.push), isNotNull);
      expect(c.kindOf('g1'), OperationKind.push);
      expect(c.busy.keys, unorderedEquals(<String>['g1', 'g2']));
    });

    test('release frees the game and is safe twice', () {
      final OperationCoordinator c = OperationCoordinator();
      final OperationLease a = c.tryBegin('g1', OperationKind.push)!;
      a.release();
      a.release();
      expect(c.busy, isEmpty);
      final OperationLease b = c.tryBegin('g1', OperationKind.push)!;
      // The old lease must not release the new one.
      a.release();
      expect(c.kindOf('g1'), OperationKind.push);
      b.release();
      expect(c.kindOf('g1'), isNull);
    });

    test('changes emits after each change, with a copy', () async {
      final OperationCoordinator c = OperationCoordinator();
      final List<Map<String, OperationKind>> seen =
          <Map<String, OperationKind>>[];
      final StreamSubscription<Map<String, OperationKind>> sub = c.changes
          .listen(seen.add);
      final OperationLease l = c.tryBegin('g1', OperationKind.push)!;
      l.release();
      l.release();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(seen, hasLength(2));
      expect(seen[0].keys, <String>['g1']);
      expect(seen[1], isEmpty);
      expect(() => seen[0]['x'] = OperationKind.push, throwsUnsupportedError);
    });
  });

  group('OperationRun', () {
    DateTime t = DateTime.utc(2025);
    DateTime clock() => t;
    setUp(() => t = DateTime.utc(2025));

    test(
      'result completes with the body value and the stream closes',
      () async {
        final OperationRun<int> run = OperationRun.start<int>(
          (OperationContext c) async => 7,
          onUnexpected: (Object e, StackTrace s) => -1,
          now: clock,
        );
        expect(await run.result, 7);
        await run.progress.toList();
      },
    );

    test('an exception in the body becomes a result, not an error', () async {
      final OperationRun<String> run = OperationRun.start<String>(
        (OperationContext c) async => throw StateError('boom'),
        onUnexpected: (Object e, StackTrace s) => 'caught ${e.runtimeType}',
        now: clock,
      );
      expect(await run.result, 'caught StateError');
    });

    test('progress is throttled to 100 ms except for a phase change', () async {
      final Completer<void> go = Completer<void>();
      late OperationContext ctx;
      final OperationRun<void> run = OperationRun.start<void>(
        (OperationContext c) async {
          ctx = c;
          await go.future;
        },
        onUnexpected: (Object e, StackTrace s) {},
        now: clock,
      );
      final List<OperationProgress> seen = <OperationProgress>[];
      run.progress.listen(seen.add);
      await Future<void>.delayed(Duration.zero);
      const OperationProgress up = OperationProgress(
        phase: OperationPhase.uploading,
        filesTotal: 10,
        bytesTotal: 100,
      );
      ctx.report(up); // phase change: emitted
      ctx.report(up.copyWith(bytesDone: 10)); // same time: held back
      t = t.add(const Duration(milliseconds: 50));
      ctx.report(up.copyWith(bytesDone: 20)); // 50 ms: held back
      expect(run.latest.bytesDone, 20);
      t = t.add(const Duration(milliseconds: 60));
      ctx.report(up.copyWith(bytesDone: 30)); // 110 ms: emitted
      ctx.report(up.copyWith(bytesDone: 40)); // held back
      ctx.report(up.copyWith(phase: OperationPhase.verifying, bytesDone: 40));
      await Future<void>.delayed(Duration.zero);
      expect(seen.map((OperationProgress p) => p.bytesDone), <int>[0, 30, 40]);
      expect(seen.last.phase, OperationPhase.verifying);
      go.complete();
      await run.result;
    });

    test('the final value is emitted before the result completes', () async {
      final Completer<void> go = Completer<void>();
      late OperationContext ctx;
      final OperationRun<void> run = OperationRun.start<void>(
        (OperationContext c) async {
          ctx = c;
          await go.future;
        },
        onUnexpected: (Object e, StackTrace s) {},
        now: clock,
      );
      final List<OperationProgress> seen = <OperationProgress>[];
      run.progress.listen(seen.add);
      await Future<void>.delayed(Duration.zero);
      const OperationProgress p = OperationProgress(
        phase: OperationPhase.uploading,
        filesDone: 1,
        filesTotal: 1,
      );
      ctx.report(p);
      ctx.report(p.copyWith(bytesDone: 5)); // held back by the throttle
      go.complete();
      await run.result;
      await Future<void>.delayed(Duration.zero);
      expect(seen.last.bytesDone, 5);
    });

    test('cancel fires the token, also after the result', () async {
      late CancelToken token;
      final OperationRun<bool> run = OperationRun.start<bool>(
        (OperationContext c) async {
          token = c.cancel;
          await c.cancel.whenCancelled;
          return true;
        },
        onUnexpected: (Object e, StackTrace s) => false,
        now: clock,
      );
      await Future<void>.delayed(Duration.zero);
      run.cancel();
      expect(await run.result, isTrue);
      expect(token.isCancelled, isTrue);
      run.cancel();
    });

    test('completed gives a run that is over', () async {
      final OperationRun<int> run = OperationRun.completed<int>(3);
      expect(await run.result, 3);
      run.cancel();
      expect(run.latest.phase, OperationPhase.scanning);
    });

    test('report after the end is ignored', () async {
      late OperationContext ctx;
      final OperationRun<int> run = OperationRun.start<int>(
        (OperationContext c) async {
          ctx = c;
          return 1;
        },
        onUnexpected: (Object e, StackTrace s) => 0,
        now: clock,
      );
      await run.result;
      ctx.report(const OperationProgress(phase: OperationPhase.finishing));
      expect(run.latest.phase, OperationPhase.scanning);
    });
  });
}
