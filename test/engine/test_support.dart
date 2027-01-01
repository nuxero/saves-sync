import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/retry.dart';
import 'package:save_sync/engine/snapshot_listing.dart';
import 'package:save_sync/platform/remote_opener.dart';

import '../fakes/faulty_remote_storage.dart';

/// A fake `Wait` that records the delays and returns at once.
final class FakeWait {
  final List<Duration> delays = <Duration>[];
  Future<void> call(Duration d) async => delays.add(d);
}

const StorageFolderRemote testRemote = StorageFolderRemote(
  id: 'r1',
  name: 'Remote',
  folder: 'locator-secret',
);

const Game testGame = Game(
  id: 'g1',
  label: 'Zelda: Breath!',
  remoteId: 'r1',
  targetFolder: 'target-locator',
);

/// The folder name of [testGame].
const String testGameFolder = 'zelda-breath';

AppConfig testConfig({Remote remote = testRemote, Game game = testGame}) =>
    AppConfig(remotes: <Remote>[remote], games: <Game>[game]);

SnapshotListing makeListing(
  RemoteOpener opener,
  OperationLog log, {
  FakeWait? wait,
  DetailsLimits limits = const DetailsLimits(),
  RetryPolicy policy = const RetryPolicy(),
}) => SnapshotListing(
  opener: opener,
  log: log,
  policy: policy,
  wait: (wait ?? FakeWait()).call,
  limits: limits,
);

/// Drains a stream into a list.
Future<List<T>> collect<T>(Stream<T> s) => s.toList();

/// Opens [gate]'s holder helper: waits until the gate has [count] arrivals.
Future<void> arrived(Gate g, [int count = 1]) => g.waitForArrivals(count);

/// Polls until [condition] holds, so a test waits for the event it needs and
/// not for a fixed time. Fails with [reason] after [timeout].
Future<void> eventually(
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'condition',
}) async {
  final Stopwatch w = Stopwatch()..start();
  while (!await condition()) {
    if (w.elapsed > timeout) {
      throw TestFailure('Timed out after $timeout waiting for: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}
