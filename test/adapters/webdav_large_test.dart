// Memory and 4 GB checks (spec webdav-remote, WD14.4, design 8.2).
//
// Needs time and disk, so it runs only with RUN_LARGE=1. The `webdav-rclone`
// CI job sets it. Two parts:
//  - against `rclone serve webdav` (WEBDAV_TEST_URL): 2.5 GiB up and down,
//    resident memory of this process must stay flat;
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
import 'package:save_sync/domain/rules/webdav_endpoint.dart';
import 'package:save_sync/platform/storage_common.dart';

import '../fakes/fake_secret_store.dart';
import '../fakes/webdav_harness.dart';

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
    '2.5 GiB to and from rclone with flat memory',
    () async {
      final FakeSecretStore secrets = FakeSecretStore();
      await secrets.writePassword(
        'r1',
        Platform.environment['WEBDAV_TEST_PASSWORD'] ?? '',
      );
      final EndpointValid e = parseWebDavEndpoint(
        _url!,
        'large-${DateTime.now().millisecondsSinceEpoch}',
      ) as EndpointValid;
      final WebDavStorage s = WebDavStorage(
        endpoint: e.endpoint,
        username: Platform.environment['WEBDAV_TEST_USER'] ?? 'test',
        remoteId: 'r1',
        secrets: secrets,
        clientFactory: () => HttpClient(
          context: SecurityContext(withTrustedRoots: false)
            ..setTrustedCertificates(
              Platform.environment['WEBDAV_TEST_CA'] ??
                  'test/fixtures/webdav/ca.pem',
            ),
        ),
      );
      // The base folder: make it through a storage on the server root.
      final EndpointValid root =
          parseWebDavEndpoint(_url!, null) as EndpointValid;
      await WebDavStorage(
        endpoint: root.endpoint,
        username: Platform.environment['WEBDAV_TEST_USER'] ?? 'test',
        remoteId: 'r1',
        secrets: secrets,
        clientFactory: () => HttpClient(
          context: SecurityContext(withTrustedRoots: false)
            ..setTrustedCertificates(
              Platform.environment['WEBDAV_TEST_CA'] ??
                  'test/fixtures/webdav/ca.pem',
            ),
        ),
      ).createFolder(RelPath([e.endpoint.basePath.single]));

      const int size = 2 * gib + 512 * mib;
      final RelPath f = RelPath(['big.bin']);
      final int upGrowth = await peakGrowth(
        () => s.upload(f, generated(size), length: size),
      );
      expect((await s.stat(f))!.size, size);

      int got = 0;
      final int downGrowth = await peakGrowth(() async {
        await for (final List<int> c in s.download(f)) {
          got += c.length;
        }
      });
      expect(got, size);
      await s.delete(f);
      // ignore: avoid_print
      print(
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
