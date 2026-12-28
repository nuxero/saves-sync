// Memory and 4 GB checks (spec webdav-remote, WD14.4, design 8.2).
//
// Needs time and disk, so it runs only with RUN_LARGE=1. The `webdav-compat`
// CI job sets it. Two parts:
//  - against the server of WEBDAV_TEST_URL (every server of the
//    `webdav-compat` job): 2.5 GiB up and down (WEBDAV_LARGE_MIB changes the
//    size), resident memory of this process must stay flat, and the time
//    after the last body byte is printed for DavLimits.putReply;
//  - against the in-process fake server in "discard" mode: 4 GiB + 1 byte,
//    which proves the length and progress arithmetic. The server stores
//    nothing, so memory stays flat there too.
@Tags(['large'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/webdav_harness.dart';
import '../fakes/webdav_test_server.dart';

const int mib = 1024 * 1024;
const int gib = 1024 * mib;
final bool _run = Platform.environment['RUN_LARGE'] == '1';
final String? _url = Platform.environment['WEBDAV_TEST_URL'];

/// Yields [total] bytes in 1 MiB chunks, never holding more than one.
Stream<List<int>> generated(int total, {void Function(int)? onChunk}) async* {
  final Uint8List chunk = Uint8List(mib);
  for (int i = 0; i < chunk.length; i++) {
    chunk[i] = i % 251;
  }
  int sent = 0;
  while (sent < total) {
    final int n = total - sent < mib ? total - sent : mib;
    sent += n;
    onChunk?.call(sent);
    yield n == mib ? chunk : Uint8List.sublistView(chunk, 0, n);
  }
}

/// Samples resident memory while [body] runs and returns the peak growth.
Future<int> peakGrowth(Future<void> Function() body) async {
  final int start = ProcessInfo.currentRss;
  int peak = start;
  final Timer t = Timer.periodic(const Duration(milliseconds: 200), (_) {
    if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
  });
  try {
    await body();
  } finally {
    t.cancel();
  }
  if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
  return peak - start;
}

void main() {
  const String skip = 'set RUN_LARGE=1 to run';

  test(
    'a large file to and from the server with flat memory',
    () async {
      final TestServer server = TestServer.fromEnvironment()!;
      addTearDown(server.cleanUp);
      final WebDavStorage s = await server.fresh();
      // 2.5 GiB unless WEBDAV_LARGE_MIB says otherwise (webdav-compat D9).
      final int size =
          (int.tryParse(Platform.environment['WEBDAV_LARGE_MIB'] ?? '') ??
              2560) *
          mib;
      final RelPath f = RelPath(['big.bin']);
      final Stopwatch clock = Stopwatch()..start();
      Duration lastChunk = Duration.zero;
      final int upGrowth = await peakGrowth(
        () => s.upload(
          f,
          generated(
            size,
            onChunk: (int sent) {
              if (sent == size) lastChunk = clock.elapsed;
            },
          ),
          length: size,
        ),
      );
      // From the last chunk handed over to the end of upload: the reply to
      // the PUT plus the size check (WC5.2, DavLimits.putReply).
      final Duration afterBody = clock.elapsed - lastChunk;
      final Duration upTime = clock.elapsed;
      expect((await s.stat(f))!.size, size);

      int got = 0;
      final Stopwatch down = Stopwatch()..start();
      final int downGrowth = await peakGrowth(() async {
        await for (final List<int> c in s.download(f)) {
          got += c.length;
        }
      });
      expect(got, size);
      await s.delete(f);
      // ignore: avoid_print
      print(
        '${server.name}: ${size ~/ mib} MiB, up ${upTime.inSeconds} s '
        '(${afterBody.inMilliseconds} ms after the last byte), '
        'down ${down.elapsed.inSeconds} s; '
        'peak growth: up ${upGrowth ~/ mib} MiB, down ${downGrowth ~/ mib} MiB',
      );
      expect(upGrowth, lessThan(200 * mib));
      expect(downGrowth, lessThan(200 * mib));
    },
    skip: !_run || _url == null ? skip : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );

  test(
    '4 GiB + 1 byte to the in-process server (discard mode)',
    () async {
      final DavHarness h = await DavHarness.start();
      addTearDown(h.close);
      h.server.discardUploads = true;
      final WebDavStorage s = h.make(base: 'b');
      const int size = 4 * gib + 1;
      final RelPath f = RelPath(['huge.bin']);
      int lastProgress = 0;
      final int growth = await peakGrowth(
        () => s.upload(
          f,
          generated(size),
          length: size,
          onProgress: (int n) => lastProgress = n,
        ),
      );
      expect(lastProgress, size);
      expect((await s.stat(f))!.size, size);
      int got = 0;
      await for (final List<int> c in s.download(f)) {
        got += c.length;
      }
      expect(got, size);
      // ignore: avoid_print
      print('peak growth: ${growth ~/ mib} MiB');
      expect(growth, lessThan(200 * mib));
    },
    skip: _run ? false : skip,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
