// The cutting proxy itself, against the fake server (spec webdav-compat,
// design 8). The same proxy cuts connections to real servers in
// webdav_server_test.dart.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:save_sync/adapters/webdav_http.dart';
import 'package:save_sync/adapters/webdav_storage.dart';
import 'package:save_sync/platform/storage_common.dart';
import 'package:save_sync/platform/storage_exception.dart';

import '../fakes/cutting_proxy.dart';
import '../fakes/webdav_harness.dart';

const int mib = 1024 * 1024;

Uint8List pattern(int n) {
  final Uint8List b = Uint8List(n);
  for (int i = 0; i < n; i++) {
    b[i] = i % 251;
  }
  return b;
}

Stream<List<int>> chunked(Uint8List b) async* {
  for (int i = 0; i < b.length; i += 64 * 1024) {
    yield Uint8List.sublistView(
      b,
      i,
      i + 64 * 1024 > b.length ? b.length : i + 64 * 1024,
    );
  }
}

void main() {
  late DavHarness h;
  late CuttingProxy p;
  late String viaProxy;
  setUp(() async {
    h = await DavHarness.start();
    p = await CuttingProxy.start('127.0.0.1', h.server.port);
    viaProxy = 'https://127.0.0.1:${p.port}${h.server.prefix}';
  });
  tearDown(() async {
    await p.close();
    await h.close();
  });

  const DavLimits limits = DavLimits(
    putReply: Duration(seconds: 10),
    downloadStall: Duration(seconds: 10),
  );

  test('a server that closes early is not counted as a cut', () async {
    final WebDavStorage s = h.make(base: 'b', url: viaProxy, limits: limits);
    h.server.dropPutAfter(mib);
    p.cutUpstreamAfter(4 * mib);
    final Uint8List data = pattern(8 * mib);
    await expectLater(
      s.upload(RelPath(['f.bin']), chunked(data), length: data.length),
      throwsA(isA<StorageNetworkError>()),
    );
    expect(p.cuts, 0);
  });

  test('passes TLS and 8 MiB both ways unchanged', () async {
    final WebDavStorage s = h.make(base: 'b', url: viaProxy, limits: limits);
    final Uint8List data = pattern(8 * mib);
    await s.upload(RelPath(['f.bin']), chunked(data), length: data.length);
    final BytesBuilder got = BytesBuilder(copy: false);
    await for (final List<int> c in s.download(RelPath(['f.bin']))) {
      got.add(c);
    }
    expect(got.takeBytes(), data);
    expect(p.cuts, 0);
  });

  test('a cut upstream ends the upload with a network error', () async {
    final WebDavStorage s = h.make(base: 'b', url: viaProxy, limits: limits);
    p.cutUpstreamAfter(4 * mib);
    final Uint8List data = pattern(8 * mib);
    await expectLater(
      s.upload(RelPath(['f.bin']), chunked(data), length: data.length),
      throwsA(isA<StorageNetworkError>()),
    );
    expect(p.cuts, 1);
    final int arrived = h.server.requestsOf('PUT').single.bodyBytes;
    expect(arrived, greaterThan(0));
    expect(arrived, lessThan(8 * mib));
  });

  test('a cut downstream ends the download with a network error', () async {
    h.server.putFile(<String>['b', 'f.bin'], pattern(8 * mib));
    final WebDavStorage s = h.make(
      base: 'b',
      url: viaProxy,
      limits: limits,
      createBase: false,
    );
    p.cutDownstreamAfter(4 * mib);
    int got = 0;
    await expectLater(() async {
      await for (final List<int> c in s.download(RelPath(['f.bin']))) {
        got += c.length;
      }
    }(), throwsA(isA<StorageNetworkError>()));
    // The body started and the armed cut, not another failure, ended it.
    expect(got, greaterThan(0));
    expect(got, lessThan(8 * mib));
    expect(p.cuts, 1);
  });
}
