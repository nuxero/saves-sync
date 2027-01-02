import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:save_sync/adapters/local_folder_access.dart';
import 'package:save_sync/adapters/remote_services.dart';
import 'package:save_sync/data/in_memory_config_repository.dart';
import 'package:save_sync/data/in_memory_operation_journal.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/models/app_config.dart';
import 'package:save_sync/domain/models/device_settings.dart';
import 'package:save_sync/domain/models/game.dart';
import 'package:save_sync/domain/operation_journal.dart';
import 'package:save_sync/domain/models/remote.dart';
import 'package:save_sync/engine/operations.dart';
import 'package:save_sync/engine/push.dart';
import 'package:save_sync/engine/recovery.dart';
import 'package:save_sync/engine/sync_error.dart';

import '../engine/test_support.dart';
import '../fakes/fake_secret_store.dart';
import '../fakes/target_trees.dart';

/// Push through the real folder access on temporary folders (spec `push`,
/// PU11.4, PU11.5, PU11.7).
void main() {
  late Directory tmp;
  late Directory target;
  late Directory remoteDir;
  late InMemoryOperationJournal journal;
  late InMemoryConfigRepository config;
  late InMemoryOperationLog log;
  late OperationCoordinator coordinator;
  late PushService service;
  late LocalFolderAccess access;
  late DateTime now;
  final String snap = '2025-03-01_12-00-00_deck';

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('push_folder_test');
    target = Directory(p.join(tmp.path, 'target'))..createSync();
    remoteDir = Directory(p.join(tmp.path, 'remote'))..createSync();
    access = LocalFolderAccess();
    journal = InMemoryOperationJournal();
    log = InMemoryOperationLog();
    coordinator = OperationCoordinator();
    now = DateTime.utc(2025, 3, 1, 12);
    config = InMemoryConfigRepository(_config(target.path, remoteDir.path));
    service = PushService(
      opener: AppRemoteOpener(
        folders: access,
        secrets: FakeSecretStore(),
        log: log,
      ),
      target: access,
      config: config,
      journal: journal,
      coordinator: coordinator,
      log: log,
      now: () => now,
    );
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  OperationRun<PushResult> start({Set<PushWarningKind>? confirmed}) =>
      service.start(
        _config(target.path, remoteDir.path),
        'g1',
        confirmed: confirmed ?? <PushWarningKind>{},
      );

  Directory snapDir() =>
      Directory(p.join(remoteDir.path, testGameFolder, snap));

  test(
    'an awkward tree arrives byte for byte, and the target is not touched',
    () async {
      final Map<String, Uint8List> files = _buildAwkward(target);
      final Map<String, String> before = _fingerprint(target);

      final PushResult r = await start().result;
      expect(r, isA<PushSucceeded>(), reason: '$r');

      // Every file, byte for byte; folders, even the empty one.
      for (final MapEntry<String, Uint8List> e in files.entries) {
        expect(
          File(p.join(snapDir().path, e.key)).readAsBytesSync(),
          e.value,
          reason: e.key,
        );
      }
      expect(Directory(p.join(snapDir().path, 'empty')).existsSync(), isTrue);
      expect(
        Directory(p.join(snapDir().path, 'with space', 'sub dir')).existsSync(),
        isTrue,
      );
      // A link to a file is pushed as a file; a link to a folder is not pushed.
      expect(
        File(p.join(snapDir().path, 'link-to-file.sav')).readAsBytesSync(),
        files['real.sav'],
      );
      expect(
        Directory(p.join(snapDir().path, 'link-to-folder')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(snapDir().path, 'link-to-folder', 'real.sav')).existsSync(),
        isFalse,
      );

      // Nothing else is on the remote: no partial, no stray file.
      expect(
        Directory(p.join(remoteDir.path, testGameFolder))
            .listSync()
            .map((FileSystemEntity e) => p.basename(e.path)),
        <String>[snap],
      );
      expect(journal.records, isEmpty);
      // The target: same names, bytes and modification times (R4.10).
      expect(_fingerprint(target), before);
    },
  );

  test(
    'a link to a folder does not make the push walk out of the target',
    () async {
      final Directory outside = Directory(p.join(tmp.path, 'outside'))
        ..createSync();
      File(p.join(outside.path, 'secret.txt')).writeAsStringSync('no');
      File(p.join(target.path, 'a.sav')).writeAsStringSync('a');
      Link(p.join(target.path, 'out')).createSync(outside.path);
      await start().result;
      expect(
        File(p.join(snapDir().path, 'out', 'secret.txt')).existsSync(),
        isFalse,
      );
      expect(File(p.join(snapDir().path, 'a.sav')).existsSync(), isTrue);
    },
  );

  test(
    'overlap is found on real folders, before anything is written',
    () async {
      final Directory inner = Directory(p.join(remoteDir.path, 'game'))
        ..createSync();
      File(p.join(inner.path, 'x')).writeAsStringSync('x');
      final AppConfig c = _config(
        inner.path,
        remoteDir.path,
      ); // target inside the remote
      final PushResult r = await service.start(c, 'g1').result;
      final PushRejected rej = r as PushRejected;
      expect(rej.error.kind, SyncErrorKind.foldersOverlap);
      expect(
        Directory(p.join(remoteDir.path, testGameFolder)).existsSync(),
        isFalse,
      );
      expect(journal.writes, 0);

      // And the reverse: the remote inside the target.
      final PushResult r2 = await service
          .start(_config(tmp.path, remoteDir.path), 'g1')
          .result;
      expect((r2 as PushRejected).error.kind, SyncErrorKind.foldersOverlap);
      // The same folder.
      final PushResult r3 = await service
          .start(_config(remoteDir.path, remoteDir.path), 'g1')
          .result;
      expect((r3 as PushRejected).error.kind, SyncErrorKind.foldersOverlap);
    },
  );

  test('a missing target folder is accessLost, nothing is written', () async {
    target.deleteSync(recursive: true);
    final PushFailed r = await start().result as PushFailed;
    expect(r.error.kind, SyncErrorKind.accessLost);
    expect(
      Directory(p.join(remoteDir.path, testGameFolder)).existsSync(),
      isFalse,
    );
  });

  test('a missing remote folder is accessLost', () async {
    File(p.join(target.path, 'a.sav')).writeAsStringSync('a');
    remoteDir.deleteSync(recursive: true);
    final PushFailed r = await start().result as PushFailed;
    expect(r.error.kind, SyncErrorKind.accessLost);
    expect(journal.records, isEmpty);
  });

  test(
    'an empty target asks first and then pushes an empty snapshot',
    () async {
      final PushNeedsConfirmation n =
          await start().result as PushNeedsConfirmation;
      expect(n.warnings.single, isA<EmptyTargetWarning>());
      expect(
        Directory(p.join(remoteDir.path, testGameFolder)).existsSync(),
        isFalse,
      );
      final PushResult r = await start(
        confirmed: <PushWarningKind>{PushWarningKind.emptyTarget},
      ).result;
      expect(r, isA<PushSucceeded>());
      expect(snapDir().existsSync(), isTrue);
      expect(snapDir().listSync(), isEmpty);
    },
  );

  test('a snapshot that exists is not overwritten', () async {
    File(p.join(target.path, 'a.sav')).writeAsStringSync('new');
    Directory(p.join(remoteDir.path, testGameFolder, snap))
        .createSync(recursive: true);
    File(p.join(snapDir().path, 'keep.sav')).writeAsStringSync('old');
    final PushFailed r = await start().result as PushFailed;
    expect(r.error.kind, SyncErrorKind.snapshotExists);
    expect(File(p.join(snapDir().path, 'keep.sav')).readAsStringSync(), 'old');
  });

  test('cancel in the middle of an upload leaves nothing behind', () async {
    // A few small files and one large one, so the cancel hits a real stream.
    for (int i = 0; i < 5; i++) {
      File(p.join(target.path, 'small$i.sav'))
          .writeAsBytesSync(bytesOf(i, 1000));
    }
    final RandomAccessFile big = File(p.join(target.path, 'big.bin'))
        .openSync(mode: FileMode.write);
    big.writeFromSync(Uint8List(1 << 20));
    big.truncateSync(192 << 20); // sparse
    big.closeSync();
    final Map<String, String> before = _fingerprint(target);

    final OperationRun<PushResult> run = start();
    run.progress.listen((OperationProgress pr) {
      if (pr.phase == OperationPhase.uploading && pr.bytesDone > (8 << 20)) {
        run.cancel();
      }
    });
    final PushResult r = await run.result;
    expect(r, isA<PushCancelled>(), reason: '$r');
    expect((r as PushCancelled).cleanup.state, PartialCleanupState.deleted);
    final Directory game = Directory(p.join(remoteDir.path, testGameFolder));
    expect(game.existsSync() ? game.listSync() : <FileSystemEntity>[], isEmpty);
    expect(journal.records, isEmpty);
    expect(_fingerprint(target), before);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a killed push is cleaned up by recovery on real folders', () async {
    File(p.join(target.path, 'a.sav')).writeAsStringSync('a');
    // Simulate the kill: a partial and its journal record, then recovery.
    final Directory partial = Directory(
      p.join(remoteDir.path, testGameFolder, '.partial-$snap'),
    )..createSync(recursive: true);
    File(p.join(partial.path, 'half.bin')).writeAsBytesSync(Uint8List(100));
    await journal.put(
      JournalRecord(
        id: 'k1',
        kind: pushJournalKind,
        gameId: 'g1',
        started: now,
        fields: <String, String>{
          'remoteId': 'r1',
          'folder': testGameFolder,
          'snapshot': snap,
          'phase': 'uploading',
        },
      ),
    );
    final StartupRecovery rec = StartupRecovery(
      journal: journal,
      coordinator: coordinator,
      log: log,
      steps: <RecoveryStep>[
        PushRecovery(
          opener: AppRemoteOpener(
            folders: access,
            secrets: FakeSecretStore(),
            log: log,
          ),
          config: config,
          log: log,
        ),
      ],
    );
    final RecoveryReport report = await rec.run(
      _config(target.path, remoteDir.path),
    );
    expect(report.byRecordId.values.single, RecoveryOutcome.cleaned);
    expect(partial.existsSync(), isFalse);
    expect(journal.records, isEmpty);
  });

  test('10,000 files arrive, every size and byte', () async {
    int total = 0;
    for (int i = 0; i < 10000; i++) {
      final Directory d = Directory(p.join(target.path, 'd${i ~/ 100}'));
      if (i % 100 == 0) d.createSync();
      final int size = i % 1000;
      total += size;
      File(p.join(d.path, 'f$i.bin')).writeAsBytesSync(bytesOf(i, size));
    }
    final Stopwatch w = Stopwatch()..start();
    final PushResult r = await start().result;
    // ignore: avoid_print
    print('10,000-file push on a temporary folder: ${w.elapsed}');
    final PushSucceeded ok = r as PushSucceeded;
    expect(ok.files, 10000);
    expect(ok.bytes, total);
    int files = 0;
    for (final FileSystemEntity e in snapDir().listSync(recursive: true)) {
      if (e is File) {
        final int i = int.parse(
          p.basename(e.path).substring(1, p.basename(e.path).length - 4),
        );
        expect(e.lengthSync(), i % 1000, reason: e.path);
        files++;
      }
    }
    expect(files, 10000);
    // Spot check content.
    for (final int i in <int>[0, 1, 999, 5000, 9999]) {
      expect(
        File(p.join(snapDir().path, 'd${i ~/ 100}', 'f$i.bin'))
            .readAsBytesSync(),
        bytesOf(i, i % 1000),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}

AppConfig _config(String targetPath, String remotePath) => AppConfig(
  device: const DeviceSettings(deviceName: 'deck'),
  remotes: <Remote>[
    StorageFolderRemote(id: 'r1', name: 'SSD', folder: remotePath),
  ],
  games: <Game>[testGame.copyWith(targetFolder: targetPath)],
);

/// Nested, empty, spaced and non-ASCII names, and the two kinds of link.
Map<String, Uint8List> _buildAwkward(Directory root) {
  final Map<String, Uint8List> files = <String, Uint8List>{};
  void file(String rel, Uint8List bytes) {
    final File f = File(p.join(root.path, rel))
      ..parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    files[rel] = bytes;
  }

  file('real.sav', bytesOf(1, 5000));
  file('zero.bin', Uint8List(0));
  file('slots/one.sav', bytesOf(2, 10));
  file('slots/deep/deeper/two.sav', bytesOf(3, 300000));
  file('with space/sub dir/a b.txt', bytesOf(4, 9));
  file('名前/ファイル.dat', bytesOf(5, 77));
  file('.hidden', bytesOf(6, 3));
  Directory(p.join(root.path, 'empty')).createSync();
  Link(p.join(root.path, 'link-to-file.sav'))
      .createSync(p.join(root.path, 'real.sav'));
  Link(p.join(root.path, 'link-to-folder'))
      .createSync(p.join(root.path, 'slots'));
  // The link to a file is pushed as a file, so it counts as a file too.
  files['link-to-file.sav'] = files['real.sav']!;
  return files;
}

/// Path to size, modification time and a hash of the bytes, for every file
/// and folder below [root], not following links.
Map<String, String> _fingerprint(Directory root) {
  final Map<String, String> out = <String, String>{};
  for (final FileSystemEntity e in root.listSync(
    recursive: true,
    followLinks: false,
  )) {
    final String rel = p.relative(e.path, from: root.path);
    if (e is File) {
      final Uint8List b = e.readAsBytesSync();
      int h = 17;
      for (final int x in b) {
        h = (h * 31 + x) & 0x3fffffff;
      }
      out[rel] =
          'f ${b.length} $h ${e.statSync().modified.microsecondsSinceEpoch}';
    } else if (e is Directory) {
      out[rel] = 'd ${e.statSync().modified.microsecondsSinceEpoch}';
    } else {
      out[rel] = 'l ${(e as Link).targetSync()}';
    }
  }
  return out;
}
