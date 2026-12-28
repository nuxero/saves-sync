// The fixes of spec webdav-compat, each against a fake-server switch that
// mimics the server that needed it (WC8.1, design 5). Every test here failed
// before its fix.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_errors.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/connection_test.dart';
import 'package:save_sync/platform/remote_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/awkward_names.dart';
import '../fakes/fake_webdav_server.dart';
import '../fakes/remote_storage_contract.dart';
import '../fakes/webdav_harness.dart';

Matcher failsWith<T extends StorageException>([Pattern? message]) => throwsA(
  isA<T>().having(
    (T e) => e.message,
    'message',
    message == null ? isNotEmpty : contains(message),
  ),
);

Stream<List<int>> bytes(List<int> b) => Stream<List<int>>.value(b);

void main() {
  late DavHarness h;
  setUp(() async => h = await DavHarness.start());
  tearDown(() => h.close());

  group('D3: rename checks the destination (ignoreOverwrite)', () {
    test('onto an existing file: refused, nothing moves, no MOVE', () async {
      h.server.ignoreOverwrite = true;
      final WebDavStorage s = h.make(base: 'b');
      await s.upload(RelPath(['a.sav']), bytes(<int>[1]), length: 1);
      await s.upload(RelPath(['b.sav']), bytes(<int>[2, 2]), length: 2);
      h.server.requests.clear();
      await expectLater(
        s.rename(RelPath(['a.sav']), RelPath(['b.sav'])),
        failsWith<StorageAlreadyExists>(),
      );
      expect(h.server.fileBytes(<String>['b', 'b.sav']), <int>[2, 2]);
      expect(h.server.exists(<String>['b', 'a.sav']), isTrue);
      expect(h.server.requestsOf('MOVE'), isEmpty);
    });

    test('a partial snapshot onto an existing snapshot is refused', () async {
      h.server.ignoreOverwrite = true;
      final WebDavStorage s = h.make(base: 'b');
      const String name = '2025-01-15_08-00-00_laptop';
      await s.createFolder(RelPath([name]));
      await s.upload(RelPath([name, 'old.sav']), bytes(<int>[9]), length: 1);
      await s.createFolder(RelPath(['.partial-$name']));
      await expectLater(
        s.rename(RelPath(['.partial-$name']), RelPath([name])),
        failsWith<StorageAlreadyExists>(),
      );
      expect(h.server.fileBytes(<String>['b', name, 'old.sav']), <int>[9]);
    });

    test('a free destination still moves with Overwrite: F', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['x']));
      await s.rename(RelPath(['x']), RelPath(['y']));
      expect(h.server.exists(<String>['b', 'y']), isTrue);
      expect(h.server.requestsOf('MOVE').single.headers['overwrite'], 'F');
    });
  });

  group('D4: slash redirects written another way (apacheSlashRedirects)', () {
    setUp(() => h.server.apacheSlashRedirects = true);

    test('stat, rename and delete of folders with awkward names', () async {
      final WebDavStorage s = h.make(base: 'b');
      for (final String n in awkward) {
        final RelPath d = RelPath(['$n (1)']);
        await s.createFolder(d);
        final RemoteEntry? e = await s.stat(d);
        expect(e?.type, EntryType.directory, reason: n);
        await s.rename(d, RelPath(['$n moved']));
        await s.delete(RelPath(['$n moved']));
        expect(await s.stat(RelPath(['$n moved'])), isNull, reason: n);
      }
      // The redirects really happened.
      expect(
        h.server.requests.where((RecordedRequest r) => r.statusSent == 301),
        isNotEmpty,
      );
    });

    test('testRemoteStorage passes', () async {
      final ConnectionTestResult r = await testRemoteStorage(h.make(base: 't'));
      expect(r.ok, isTrue, reason: '${r.firstError}');
      expect(r.leftovers, isEmpty);
    });

    test('a redirect to another folder is still refused', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['real']));
      h.server.redirect(
        'PROPFIND',
        '/dav/b/real',
        'https://127.0.0.1:${h.server.port}/dav/b/other/',
        301,
      );
      await expectLater(
        s.stat(RelPath(['real'])),
        failsWith<StorageOtherError>('moved'),
      );
    });
  });

  group('contract with Apache-style slash redirects', () {
    late DavHarness ah;
    setUpAll(() async {
      ah = await DavHarness.start();
      ah.server.apacheSlashRedirects = true;
    });
    tearDownAll(() => ah.close());
    remoteStorageContract(() => ah.make());
  });

  group('F1: PUT into a missing folder answers 500 (nginx)', () {
    setUp(() => h.server.put500WhenParentMissing = true);

    test('is StorageNotFound, not a network error', () async {
      final WebDavStorage s = h.make(base: 'b');
      await expectLater(
        s.upload(RelPath(['nope', 'x.sav']), bytes(<int>[1]), length: 1),
        failsWith<StorageNotFound>('folder to put this in'),
      );
    });

    test('a 500 with the folder there stays a network error', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['g']));
      h.server.forceStatus('PUT', 500, times: 1);
      await expectLater(
        s.upload(RelPath(['g', 'x.sav']), bytes(<int>[1]), length: 1),
        failsWith<StorageNetworkError>(),
      );
    });

    test('a cancel during the folder check ends at once', () async {
      final WebDavStorage s = h.make(base: 'b');
      h.server.stall('PROPFIND');
      final CancelToken token = CancelToken();
      Timer(const Duration(milliseconds: 200), token.cancel);
      final Stopwatch w = Stopwatch()..start();
      await expectLater(
        s.upload(
          RelPath(['nope', 'x.sav']),
          bytes(<int>[1]),
          length: 1,
          cancel: token,
        ),
        throwsA(isA<StorageCancelled>()),
      );
      expect(w.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('a check that runs out of time keeps the network error', () async {
      final WebDavStorage s = h.make(
        base: 'b',
        limits: const DavLimits(cleanup: Duration(milliseconds: 300)),
      );
      h.server.stall('PROPFIND');
      final Stopwatch w = Stopwatch()..start();
      await expectLater(
        s.upload(RelPath(['nope', 'x.sav']), bytes(<int>[1]), length: 1),
        failsWith<StorageNetworkError>(),
      );
      expect(w.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a missing base path names the base path', () async {
      final WebDavStorage s = h.make(base: 'gone', createBase: false);
      await expectLater(
        s.upload(RelPath(['x.sav']), bytes(<int>[1]), length: 1),
        failsWith<StorageNotFound>('base path'),
      );
    });
  });

  group('contract with nginx-style 500 on a missing folder', () {
    late DavHarness nh;
    setUpAll(() async {
      nh = await DavHarness.start();
      nh.server.put500WhenParentMissing = true;
    });
    tearDownAll(() => nh.close());
    remoteStorageContract(() => nh.make());
  });

  group('a redirect body that trickles in', () {
    test('a slash redirect does not wait for the whole body', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.createFolder(RelPath(['real']));
      h.server.redirectBodyTrickle = const Duration(milliseconds: 300);
      h.server.redirect(
        'PROPFIND',
        '/dav/b/real',
        'https://127.0.0.1:${h.server.port}/dav/b/real/',
        301,
      );
      final Stopwatch w = Stopwatch()..start();
      expect((await s.stat(RelPath(['real'])))?.type, EntryType.directory);
      // 64 bytes at 300 ms would take 19 s; the body is dropped after 2 s.
      expect(w.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('the PUT-500 check stays inside its limit', () async {
      final DavHarness ph = await DavHarness.start(plainHttp: true);
      addTearDown(ph.close);
      ph.server.put500WhenParentMissing = true;
      ph.server.redirectBodyTrickle = const Duration(milliseconds: 300);
      ph.server.redirect(
        'PROPFIND',
        '/dav/b/nope/',
        'https://127.0.0.1:${ph.server.port}/dav/b/nope/',
        301,
      );
      final WebDavStorage s = ph.make(
        base: 'b',
        limits: const DavLimits(cleanup: Duration(milliseconds: 300)),
      );
      final Stopwatch w = Stopwatch()..start();
      await expectLater(
        s.upload(RelPath(['nope', 'x.sav']), bytes(<int>[1]), length: 1),
        failsWith<StorageNetworkError>(),
      );
      expect(w.elapsed, lessThan(const Duration(milliseconds: 1500)));
    });
  });

  group('F2: a name the server refuses (Nextcloud .part)', () {
    setUp(() => h.server.refuseNamesEndingWith = '.part');

    test('upload, createFolder and rename say the name is refused', () async {
      final WebDavStorage s = h.make(base: 'b');
      await expectLater(
        s.upload(RelPath(['game.part']), bytes(<int>[1]), length: 1),
        failsWith<StorageOtherError>(nameRefusedMessage),
      );
      await expectLater(
        s.createFolder(RelPath(['dir.part'])),
        failsWith<StorageOtherError>(nameRefusedMessage),
      );
      await s.upload(RelPath(['ok.sav']), bytes(<int>[1]), length: 1);
      await expectLater(
        s.rename(RelPath(['ok.sav']), RelPath(['ok.part'])),
        failsWith<StorageOtherError>(nameRefusedMessage),
      );
    });
  });

  group('F3: a server that hides dot names in listings (nginx dav-ext)', () {
    test('testRemoteStorage stops at listShowsNew and cleans up', () async {
      h.server.hideDotNames = true;
      final WebDavStorage s = h.make(base: 't');
      final ConnectionTestResult r = await testRemoteStorage(s);
      expect(r.ok, isFalse);
      expect(r.firstFailure!.step, ConnectionStep.listShowsNew);
      expect(r.firstError!.message, hiddenNamesMessage);
      expect(r.leftovers, isEmpty);
      h.server.hideDotNames = false;
      expect(await s.list(RelPath.root), isEmpty);
    });
  });

  group('WC3.9: never chunked', () {
    test('an empty file is sent with Content-Length: 0', () async {
      final WebDavStorage s = h.make(base: 'b');
      await s.upload(
        RelPath(['empty.sav']),
        const Stream<List<int>>.empty(),
        length: 0,
      );
      final RecordedRequest put = h.server.requestsOf('PUT').single;
      expect(put.headers['content-length'], '0');
      expect(put.headers.containsKey('transfer-encoding'), isFalse);
    });

    test('a 4 GiB + 1 file is sent with its length, not chunked', () async {
      // The server answers before the body, so no 4 GiB are sent.
      h.server.answerPutEarly(413, close: true);
      final WebDavStorage s = h.make(base: 'b');
      const int length = 4 * 1024 * 1024 * 1024 + 1;
      Stream<List<int>> endless() async* {
        final List<int> chunk = List<int>.filled(64 * 1024, 0);
        while (true) {
          yield chunk;
        }
      }

      await expectLater(
        s.upload(RelPath(['big.bin']), endless(), length: length),
        throwsA(isA<StorageException>()),
      );
      final RecordedRequest put = h.server.requestsOf('PUT').first;
      expect(put.headers['content-length'], '$length');
      expect(put.headers.containsKey('transfer-encoding'), isFalse);
    });
  });
}
