import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/retry.dart';
import 'package:save_sync/engine/sync_error.dart';

import '../engine/test_support.dart';
import '../fakes/cutting_proxy.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/target_trees.dart';
import '../fakes/webdav_harness.dart';

const String _pw = 'pw-SENTINEL-9d3e';

/// Keeps entries exactly as written, so the test sees what the engine logged
/// and not what the redaction filter let through.
class _RawLog implements OperationLog {
  final List<String> lines = <String>[];
  @override
  Future<void> add(
    LogLevel level,
    String operation,
    String message, {
    Map<String, String> fields = const <String, String>{},
  }) async => lines.add('${level.name} $operation $message $fields');

  @override
  Future<List<LogEntry>> read({int? limit}) async => <LogEntry>[];
}

const int mib = 1024 * 1024;

void main() {
  late DavHarness dav;
  late Directory tmp;
  late Directory target;
  late _RawLog log;
  late InMemoryOperationJournal journal;
  late InMemoryConfigRepository config;
  late OperationCoordinator coordinator;
  final DateTime now = DateTime.utc(2025, 3, 1, 12);
  const String snap = '2025-03-01_12-00-00_deck';

  setUp(() async {
    dav = await DavHarness.start(password: _pw);
    dav.server.makeDir(<String>['base']);
    tmp = Directory.systemTemp.createTempSync('push_webdav_test');
    target = Directory(p.join(tmp.path, 'target'))..createSync();
    log = _RawLog();
    journal = InMemoryOperationJournal();
    coordinator = OperationCoordinator();
    config = InMemoryConfigRepository();
  });
  tearDown(() async {
    await dav.close();
    tmp.deleteSync(recursive: true);
  });

  WebDavRemote remote({String? url}) => WebDavRemote(
    id: 'r1',
    name: 'NAS',
    url: url ?? dav.server.url,
    basePath: 'base',
    username: dav.server.username,
  );

  AppConfig cfg({String? url}) => AppConfig(
    device: const DeviceSettings(deviceName: 'deck'),
    remotes: <Remote>[remote(url: url)],
    games: <Game>[testGame.copyWith(targetFolder: target.path)],
  );

  PushService service() => PushService(
    opener: AppRemoteOpener(
      folders: LocalFolderAccess(),
      secrets: dav.secrets,
      log: log,
      clientFactory: FakeWebDavServer.trustingClient,
    ),
    target: LocalFolderAccess(),
    config: config,
    journal: journal,
    coordinator: coordinator,
    log: log,
    // No real waiting between repeats.
    policy: const RetryPolicy(
      delays: <Duration>[Duration.zero, Duration.zero, Duration.zero],
    ),
    now: () => now,
  );

  List<String> partsOnServer() => dav.server.requests
      .where((RecordedRequest r) => r.path.contains('.partial-'))
      .map((RecordedRequest r) => r.method)
      .toList();

  bool onServer(List<String> segs) =>
      dav.server.exists(<String>['base', testGameFolder, ...segs]);

  void makeTarget({int bigMiB = 0}) {
    File(p.join(target.path, 'a.sav')).writeAsBytesSync(bytesOf(1, 4000));
    Directory(p.join(target.path, 'sub dir')).createSync();
    File(p.join(target.path, 'sub dir', 'b c.sav'))
        .writeAsBytesSync(bytesOf(2, 99));
    Directory(p.join(target.path, 'empty')).createSync();
    if (bigMiB > 0) {
      File(p.join(target.path, 'big.bin'))
          .writeAsBytesSync(bytesOf(3, bigMiB * mib));
    }
  }

  String leakText(Iterable<String> extra) {
    final String auth = base64.encode(
      utf8.encode('${dav.server.username}:$_pw'),
    );
    final String all = <String>[...log.lines, ...extra].join('\n');
    expect(all, isNot(contains(_pw)), reason: 'password leaked');
    expect(all, isNot(contains(auth)), reason: 'Authorization value leaked');
    expect(all, isNot(contains('Authorization')));
    expect(all, isNot(contains('Basic ')));
    return all;
  }

  test('a push over WebDAV: files, folders and the name', () async {
    makeTarget();
    final PushResult r = await service().start(cfg(), 'g1').result;
    expect(r, isA<PushSucceeded>(), reason: '$r');
    expect(
      dav.server.fileBytes(<String>['base', testGameFolder, snap, 'a.sav']),
      bytesOf(1, 4000),
    );
    expect(
      dav.server.fileBytes(<String>[
        'base',
        testGameFolder,
        snap,
        'sub dir',
        'b c.sav',
      ]),
      bytesOf(2, 99),
    );
    expect(onServer(<String>[snap, 'empty']), isTrue);
    expect(onServer(<String>['.partial-$snap']), isFalse);
    expect(journal.records, isEmpty);
    leakText(<String>[]);
  });

  test(
    'a wrong password: wrongCredentials, nothing written, no leak',
    () async {
      makeTarget();
      await dav.secrets.writePassword('r1', 'not-the-password');
      final PushFailed r =
          await service().start(cfg(), 'g1').result as PushFailed;
      expect(r.error.kind, SyncErrorKind.wrongCredentials);
      expect(r.cleanup.state, PartialCleanupState.notCreated);
      expect(dav.server.requestsOf('MKCOL'), isEmpty);
      expect(dav.server.requestsOf('PUT'), isEmpty);
      expect(journal.records, isEmpty);
      leakText(<String>[r.error.message]);
    },
  );

  test('a missing base path: basePathMissing, nothing created', () async {
    makeTarget();
    final AppConfig c = AppConfig(
      device: const DeviceSettings(deviceName: 'deck'),
      remotes: <Remote>[
        WebDavRemote(
          id: 'r1',
          name: 'NAS',
          url: dav.server.url,
          basePath: 'no-base',
          username: dav.server.username,
        ),
      ],
      games: <Game>[testGame.copyWith(targetFolder: target.path)],
    );
    final PushFailed r = await service().start(c, 'g1').result as PushFailed;
    expect(r.error.kind, SyncErrorKind.basePathMissing);
    expect(dav.server.requestsOf('MKCOL'), isEmpty);
  });

  test(
    'a full disk (507): the push fails and the partial is deleted',
    () async {
      makeTarget(bigMiB: 2);
      dav.server.answerPutEarly(507, close: false);
      final PushFailed r =
          await service().start(cfg(), 'g1').result as PushFailed;
      expect(r.error.message, contains('no space'));
      expect(r.cleanup.state, PartialCleanupState.deleted);
      expect(onServer(<String>['.partial-$snap']), isFalse);
      expect(journal.records, isEmpty);
      leakText(<String>[r.error.message]);
    },
  );

  test('a dropped connection: a network error after the repeats, and the partial is gone', () async {
    makeTarget(bigMiB: 6);
    final CuttingProxy proxy = await CuttingProxy.start(
      '127.0.0.1',
      dav.server.port,
    );
    addTearDown(proxy.close);
    proxy.cutUpstreamAfter(3 * mib);
    final String viaProxy =
        'https://127.0.0.1:${proxy.port}${dav.server.prefix}';
    final PushFailed r =
        await service().start(cfg(url: viaProxy), 'g1').result as PushFailed;
    expect(r.error.kind, SyncErrorKind.network);
    expect(r.cleanup.state, PartialCleanupState.deleted);
    expect(onServer(<String>['.partial-$snap']), isFalse);
    expect(onServer(<String>[snap]), isFalse);
    expect(journal.records, isEmpty);
    // Four attempts on the big file, none of them left a file behind.
    expect(proxy.cuts, greaterThanOrEqualTo(4));
  });

  test('a dropped connection that heals: the repeat works and the snapshot is complete', () async {
    makeTarget(bigMiB: 6);
    final CuttingProxy proxy = await CuttingProxy.start(
      '127.0.0.1',
      dav.server.port,
    );
    addTearDown(proxy.close);
    proxy.cutUpstreamAfter(3 * mib);
    final String viaProxy =
        'https://127.0.0.1:${proxy.port}${dav.server.prefix}';
    // After the first cut the network "comes back".
    Timer.periodic(const Duration(milliseconds: 5), (Timer t) {
      if (proxy.cuts >= 1) {
        proxy.clear();
        t.cancel();
      }
    });
    final PushResult r = await service().start(cfg(url: viaProxy), 'g1').result;
    expect(r, isA<PushSucceeded>(), reason: '$r');
    expect(
      dav.server.fileBytes(<String>['base', testGameFolder, snap, 'big.bin']),
      bytesOf(3, 6 * mib),
    );
  });

  test('cancel in the middle of an upload: no partial, no snapshot, target unchanged', () async {
    makeTarget(bigMiB: 48);
    final List<int> before = File(p.join(target.path, 'big.bin'))
        .readAsBytesSync();
    final OperationRun<PushResult> run = service().start(cfg(), 'g1');
    run.progress.listen((OperationProgress pr) {
      if (pr.phase == OperationPhase.uploading && pr.bytesDone > 2 * mib) {
        run.cancel();
      }
    });
    final PushResult r = await run.result;
    expect(r, isA<PushCancelled>(), reason: '$r');
    expect((r as PushCancelled).cleanup.state, PartialCleanupState.deleted);
    expect(onServer(<String>['.partial-$snap']), isFalse);
    expect(onServer(<String>[snap]), isFalse);
    expect(journal.records, isEmpty);
    expect(File(p.join(target.path, 'big.bin')).readAsBytesSync(), before);
    expect(coordinator.busy, isEmpty);
    expect(partsOnServer(), contains('DELETE'));
    leakText(<String>[]);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a snapshot that exists on the server is not overwritten', () async {
    makeTarget();
    dav.server.putFile(
      <String>['base', testGameFolder, snap, 'keep.sav'],
      <int>[7],
    );
    final PushFailed r =
        await service().start(cfg(), 'g1').result as PushFailed;
    expect(r.error.kind, SyncErrorKind.snapshotExists);
    expect(
      dav.server.fileBytes(<String>['base', testGameFolder, snap, 'keep.sav']),
      <int>[7],
    );
    expect(dav.server.requestsOf('DELETE'), isEmpty);
  });

  test('the whole log holds no password and no header', () async {
    makeTarget();
    await service().start(cfg(), 'g1').result;
    leakText(<String>[]);
    expect(log.lines.join('\n'), isNot(contains('sub dir')));
    expect(log.lines.join('\n'), isNot(contains('a.sav')));
  });

  test(
    'a 2 GiB file streams with flat memory',
    () async {
      dav.server.discardUploads = true;
      final File big = File(p.join(target.path, 'huge.bin'));
      final RandomAccessFile raf = big.openSync(mode: FileMode.write);
      raf.truncateSync(2 * 1024 * mib); // sparse
      raf.closeSync();
      final int start = ProcessInfo.currentRss;
      int peak = start;
      final Timer t = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
      });
      final PushResult r = await service().start(cfg(), 'g1').result;
      t.cancel();
      expect(r, isA<PushSucceeded>(), reason: '$r');
      // ignore: avoid_print
      print('peak growth: ${(peak - start) ~/ mib} MiB');
      expect(peak - start, lessThan(200 * mib));
    },
    skip: Platform.environment['RUN_LARGE'] == '1'
        ? false
        : 'set RUN_LARGE=1 to run',
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
