import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/data/in_memory_operation_log.dart';
import 'package:save_sync/domain/operation_log.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/fake_webdav_server.dart';
import '../fakes/webdav_harness.dart';

Stream<List<int>> chunks(List<int> b, [int size = 64 * 1024]) async* {
  for (int i = 0; i < b.length; i += size) {
    yield b.sublist(i, min(i + size, b.length));
  }
}

Future<List<int>> readAll(Stream<List<int>> s) async {
  final BytesBuilder b = BytesBuilder();
  await for (final List<int> c in s) {
    b.add(c);
  }
  return b.takeBytes();
}

List<int> pattern(int n) => List<int>.generate(n, (int i) => (i * 31) % 251);

Future<void> eventually(bool Function() ok) async {
  for (int i = 0; i < 40 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  late DavHarness h;
  late WebDavStorage s;
  final RelPath f = RelPath(['f.sav']);
  setUp(() async {
    h = await DavHarness.start();
    s = h.make(base: 'b');
  });
  tearDown(() => h.close());

  group('upload', () {
    test('sends Content-Length, never chunked, and the exact bytes', () async {
      final List<int> data = pattern(3 * 1024 * 1024 + 17);
      await s.upload(f, chunks(data, 100000), length: data.length);
      final RecordedRequest put = h.server.requestsOf('PUT').single;
      expect(put.headers['content-length'], '${data.length}');
      expect(put.headers.containsKey('transfer-encoding'), isFalse);
      expect(h.server.fileBytes(['b', 'f.sav']), data);
    });

    test('progress rises, never passes length, and ends at length', () async {
      final List<int> data = pattern(1024 * 1024);
      final List<int> seen = <int>[];
      await s.upload(
        f,
        chunks(data, 100000),
        length: data.length,
        onProgress: seen.add,
      );
      expect(seen, isNotEmpty);
      expect(seen.last, data.length);
      expect(seen.every((int n) => n <= data.length), isTrue);
      for (int i = 1; i < seen.length; i++) {
        expect(seen[i], greaterThanOrEqualTo(seen[i - 1]));
      }
    });

    test('a stream that is too long stops and removes the file', () async {
      h.server.keepPartialUploads = true;
      await expectLater(
        s.upload(f, chunks(pattern(300000)), length: 100000),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('longer'),
          ),
        ),
      );
      await eventually(() => !h.server.exists(['b', 'f.sav']));
      expect(h.server.exists(['b', 'f.sav']), isFalse);
      expect(h.server.requestsOf('DELETE'), hasLength(1));
    });

    test('a stream that is too short aborts and removes the file', () async {
      h.server.keepPartialUploads = true;
      await expectLater(
        s.upload(f, chunks(pattern(100000)), length: 300000),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('shorter'),
          ),
        ),
      );
      await eventually(() => !h.server.exists(['b', 'f.sav']));
      expect(h.server.exists(['b', 'f.sav']), isFalse);
    });

    test('a failed PUT onto an existing folder leaves the folder', () async {
      h.server.makeDir(['b', 'f.sav']);
      h.server.putFile(['b', 'f.sav', 'keep'], <int>[1, 2, 3]);
      await expectLater(
        s.upload(f, chunks(pattern(100000)), length: 300000),
        throwsA(isA<StorageOtherError>()),
      );
      expect(h.server.fileBytes(['b', 'f.sav', 'keep']), <int>[1, 2, 3]);
      expect(h.server.requestsOf('DELETE'), isEmpty);
    });

    test('a failed folder check before cleanup deletes nothing', () async {
      h.server.makeDir(['b', 'f.sav']);
      h.server.putFile(['b', 'f.sav', 'keep'], <int>[1, 2, 3]);
      h.server.forceStatus('PROPFIND', 503);
      await expectLater(
        s.upload(f, chunks(pattern(100000)), length: 300000),
        throwsA(isA<StorageOtherError>()),
      );
      expect(h.server.requestsOf('PROPFIND'), hasLength(1));
      expect(h.server.requestsOf('DELETE'), isEmpty);
      expect(h.server.fileBytes(['b', 'f.sav', 'keep']), <int>[1, 2, 3]);
    });

    test(
      'cancel in the middle removes a partial file the server kept',
      () async {
        h.server.keepPartialUploads = true;
        final CancelToken t = CancelToken();
        Stream<List<int>> slow() async* {
          for (int i = 0; i < 100; i++) {
            if (i == 3) t.cancel();
            await Future<void>.delayed(const Duration(milliseconds: 10));
            yield List<int>.filled(1000, 1);
          }
        }

        await expectLater(
          s.upload(f, slow(), length: 100000, cancel: t),
          throwsA(isA<StorageCancelled>()),
        );
        await eventually(() => !h.server.exists(['b', 'f.sav']));
        expect(h.server.exists(['b', 'f.sav']), isFalse);
        expect(h.server.requestsOf('DELETE'), isNotEmpty);
      },
    );

    test(
      'a dropped connection: network error, no DELETE, retry replaces',
      () async {
        h.server.putFile(['b', 'f.sav'], <int>[9, 9, 9]);
        final List<int> data = pattern(6 * 1024 * 1024);
        h.server.dropPutAfter(2 * 1024 * 1024);
        await expectLater(
          s.upload(f, chunks(data, 256 * 1024), length: data.length),
          throwsA(isA<StorageNetworkError>()),
        );
        expect(h.server.requestsOf('DELETE'), isEmpty);
        h.server.clearFaults();
        await s.upload(f, chunks(data, 256 * 1024), length: data.length);
        expect(h.server.fileBytes(['b', 'f.sav']), data);
      },
    );

    test(
      '507 with a server that keeps reading: the no-space message',
      () async {
        h.server.answerPutEarly(507, close: false);
        final List<int> data = pattern(2 * 1024 * 1024);
        await expectLater(
          s.upload(f, chunks(data, 256 * 1024), length: data.length),
          throwsA(
            isA<StorageOtherError>().having(
              (e) => e.message,
              'message',
              contains('no space'),
            ),
          ),
        );
      },
    );

    test('507 with a server that closes: an error, never a hang', () async {
      h.server.answerPutEarly(507, close: true);
      final List<int> data = pattern(40 * 1024 * 1024);
      Object? err;
      try {
        await s
            .upload(f, chunks(data, 1024 * 1024), length: data.length)
            .timeout(const Duration(seconds: 20));
      } catch (e) {
        err = e;
      }
      // The reply is lost when the socket closes (design 8.1), so the user
      // sees either message. The call must end.
      expect(err, anyOf(isA<StorageNetworkError>(), isA<StorageOtherError>()));
    });

    test('a closed socket hides a 403: the probe finds it', () async {
      h.server
        ..answerPutEarly(403, close: true)
        ..forceStatus('PROPFIND', 403);
      final List<int> data = pattern(40 * 1024 * 1024);
      await expectLater(
        s.upload(f, chunks(data, 1024 * 1024), length: data.length),
        throwsA(
          isA<StorageAuthFailed>().having(
            (e) => e.reason,
            'reason',
            AuthFailedReason.forbidden,
          ),
        ),
      );
    });

    test('a size that differs after PUT fails and removes the file', () async {
      h.server.sizeLie = 1;
      await expectLater(
        s.upload(f, chunks(<int>[1, 2, 3]), length: 3),
        throwsA(
          isA<StorageOtherError>().having(
            (e) => e.message,
            'message',
            contains('stored 4 bytes instead of 3'),
          ),
        ),
      );
      expect(h.server.exists(['b', 'f.sav']), isFalse);
    });

    test('no size in PROPFIND: HEAD is used', () async {
      h.server.reportSize = false;
      await s.upload(f, chunks(<int>[1, 2, 3]), length: 3);
      expect(h.server.requestsOf('HEAD'), hasLength(1));
    });

    test('no size anywhere: the upload passes and logs once', () async {
      final InMemoryOperationLog log = InMemoryOperationLog();
      s = h.make(base: 'c', log: log);
      h.server
        ..reportSize = false
        ..headReportsSize = false;
      await s.upload(f, chunks(<int>[1, 2, 3]), length: 3);
      await s.upload(RelPath(['g']), chunks(<int>[1]), length: 1);
      final List<LogEntry> l = (await log.read())
          .where((LogEntry e) => e.operation == 'webdav.size_unverified')
          .toList();
      expect(l, hasLength(1));
      expect(l.single.level, LogLevel.warning);
    });

    test('a 4xx on the PUT writes no size-check request', () async {
      h.server.forceStatus('PUT', 403);
      await expectLater(
        s.upload(f, chunks(<int>[1]), length: 1),
        throwsA(isA<StorageAuthFailed>()),
      );
      expect(h.server.requestsOf('PROPFIND'), isEmpty);
    });
  });

  group('download', () {
    final List<int> data = pattern(5 * 1024 * 1024 + 3);
    setUp(() => h.server.putFile(['b', 'f.sav'], data));

    test('streams the exact bytes with rising progress', () async {
      final List<int> seen = <int>[];
      expect(await readAll(s.download(f, onProgress: seen.add)), data);
      expect(seen.last, data.length);
    });

    test('a slow listener still gets every byte', () async {
      final BytesBuilder b = BytesBuilder();
      final Completer<void> done = Completer<void>();
      late StreamSubscription<List<int>> sub;
      sub = s
          .download(f)
          .listen(
            (List<int> c) async {
              sub.pause();
              b.add(c);
              await Future<void>.delayed(const Duration(milliseconds: 5));
              sub.resume();
            },
            onDone: done.complete,
            onError: done.completeError,
          );
      await done.future.timeout(const Duration(seconds: 20));
      expect(b.takeBytes(), data);
    });

    test('a body cut short with Content-Length is a network error', () async {
      h.server.dropGetAfter(1024 * 1024);
      int got = 0;
      Object? err;
      try {
        await for (final List<int> c in s.download(f)) {
          got += c.length;
        }
      } catch (e) {
        err = e;
      }
      expect(got, lessThan(data.length));
      expect(err, isA<StorageNetworkError>());
    });

    test(
      'a body cut short without Content-Length is a network error',
      () async {
        h.server
          ..chunkedDownloads = true
          ..dropGetAfter(1024 * 1024);
        Object? err;
        try {
          await readAll(s.download(f));
        } catch (e) {
          err = e;
        }
        expect(err, isA<StorageNetworkError>());
      },
    );

    test('a chunked body without a drop is complete', () async {
      h.server.chunkedDownloads = true;
      expect(await readAll(s.download(f)), data);
    });

    test('asks for identity and does not decompress', () async {
      h.server.gzipHeaderOnGet = true;
      expect(await readAll(s.download(f)), data);
      expect(
        h.server.requestsOf('GET').single.headers['accept-encoding'],
        'identity',
      );
    });

    test('a listener that cancels closes the request', () async {
      final StreamSubscription<List<int>> sub = s.download(f).listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();
      // A new call on the same storage still works.
      expect(await s.stat(f), isNotNull);
    });
  });
}
