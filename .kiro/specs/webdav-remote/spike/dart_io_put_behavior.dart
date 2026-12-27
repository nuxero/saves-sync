import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

const mib = 1024 * 1024;
final chunk = Uint8List(mib);

Stream<List<int>> gen(int total, {Duration? pace, void Function(int)? onSent}) async* {
  var sent = 0;
  while (sent < total) {
    final n = total - sent < mib ? total - sent : mib;
    if (pace != null) await Future<void>.delayed(pace);
    sent += n;
    onSent?.call(sent);
    yield n == mib ? chunk : Uint8List(n);
  }
}

/// Raw server. mode: early507keep | early507close | dropMid | stallBody | ok
Future<(ServerSocket, Future<void> Function())> server(String mode,
    {int dropAfter = 5 * mib, Map<String, Object>? stats}) async {
  final ss = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  ss.listen((s) {
    final buf = BytesBuilder();
    var gotHeaders = false;
    var body = 0;
    s.listen((d) {
      if (!gotHeaders) {
        buf.add(d);
        final t = String.fromCharCodes(buf.toBytes());
        final i = t.indexOf('\r\n\r\n');
        if (i < 0) return;
        gotHeaders = true;
        body = buf.length - (i + 4);
        if (mode == 'early507keep' || mode == 'early507close') {
          s.add('HTTP/1.1 507 Insufficient Storage\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'.codeUnits);
          s.flush();
          if (mode == 'early507close') s.destroy();
        }
      } else {
        body += d.length;
      }
      stats?['bodyBytesServer'] = body;
      if (mode == 'dropMid' && body >= dropAfter) s.destroy();
      if (mode == 'ok' && body >= ((stats?['expect'] as int?) ?? (1 << 60))) {
        s.add('HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n'.codeUnits);
      }
    }, onError: (_) {}, onDone: () {});
  });
  return (ss, () async => ss.close());
}

String fmt(Object? e) => e == null ? 'null' : '${e.runtimeType}: ${e.toString().split('\n').first}';

Future<void> naive(String name, String mode, {int total = 50 * mib, int len = 50 * mib, int dropAfter = 5 * mib}) async {
  final stats = <String, Object>{'expect': len};
  final (ss, close) = await server(mode, dropAfter: dropAfter, stats: stats);
  final c = HttpClient()..autoUncompress = false;
  final sw = Stopwatch()..start();
  var sent = 0;
  String addStreamResult = 'completed', closeResult = '?';
  final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
  req.contentLength = len;
  String doneResult = 'pending';
  req.done.then(
      (r) => doneResult = 'response ${r.statusCode} at ${sw.elapsedMilliseconds}ms (client handed ${(sent / mib).round()} MiB)',
      onError: (Object e) => doneResult = 'error ${fmt(e)} at ${sw.elapsedMilliseconds}ms (client handed ${(sent / mib).round()} MiB)');
  try {
    await req
        .addStream(gen(total, pace: const Duration(milliseconds: 2), onSent: (n) => sent = n))
        .timeout(const Duration(seconds: 20));
  } catch (e) {
    addStreamResult = fmt(e);
  }
  try {
    final r = await req.close().timeout(const Duration(seconds: 5));
    closeResult = 'response ${r.statusCode}';
    await r.drain<void>();
  } catch (e) {
    closeResult = fmt(e);
  }
  await Future<void>.delayed(const Duration(milliseconds: 100));
  print('--- $name\n  addStream: $addStreamResult (client handed $sent bytes, server saw ${stats['bodyBytesServer']})\n'
      '  close():  $closeResult\n  done:     $doneResult\n  total ${sw.elapsedMilliseconds}ms');
  c.close(force: true);
  await close();
}

/// Variant B: stop sending when `done` yields an early response.
Future<void> racing(String name, String mode) async {
  final stats = <String, Object>{};
  final (ss, close) = await server(mode, stats: stats);
  final c = HttpClient();
  final sw = Stopwatch()..start();
  var sent = 0;
  final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
  req.contentLength = 200 * mib;
  final early = Completer<int>();
  req.done.then((r) {
    if (!early.isCompleted) early.complete(r.statusCode);
  }, onError: (Object e) {
    if (!early.isCompleted) early.completeError(e);
  });
  final write = req.addStream(gen(200 * mib, pace: const Duration(milliseconds: 2), onSent: (n) => sent = n));
  String result;
  try {
    final r = await Future.any<Object>([early.future.then((s) => 'early:$s'), write.then((_) => 'written')])
        .timeout(const Duration(seconds: 10));
    result = '$r after ${sw.elapsedMilliseconds}ms, client had handed ${(sent / mib).round()} MiB of 200';
    if (r.toString().startsWith('early')) req.abort();
  } catch (e) {
    result = 'error ${fmt(e)}';
  }
  await write.then((_) => null, onError: (Object e) {
    result += ' | addStream after abort: ${fmt(e)}';
    return null;
  });
  print('--- $name\n  $result  (server saw ${stats['bodyBytesServer']} bytes)');
  c.close(force: true);
  await close();
}

Future<void> shortStream() async {
  final stats = <String, Object>{'expect': 10 * mib};
  final (ss, close) = await server('ok', stats: stats);
  final c = HttpClient();
  final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
  req.contentLength = 10 * mib;
  String r1 = 'completed';
  try {
    await req.addStream(gen(4 * mib));
  } catch (e) {
    r1 = fmt(e);
  }
  String r2;
  try {
    final r = await req.close().timeout(const Duration(seconds: 5));
    r2 = 'response ${r.statusCode}';
  } catch (e) {
    r2 = fmt(e);
  }
  print('--- (c) short stream (4 of 10 MiB)\n  addStream: $r1\n  close(): $r2\n  server saw ${stats['bodyBytesServer']} bytes');
  c.close(force: true);
  await close();
}

Future<void> abortCases() async {
  {
    final stats = <String, Object>{};
    final (ss, close) = await server('ok', stats: stats);
    final c = HttpClient();
    final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
    req.contentLength = 500 * mib;
    final w = req.addStream(gen(500 * mib, pace: const Duration(milliseconds: 2)));
    Timer(const Duration(milliseconds: 300), () => req.abort(StateError('cancelled')));
    final sw = Stopwatch()..start();
    String r1 = 'completed', r2 = 'completed';
    try {
      await w.timeout(const Duration(seconds: 5));
    } catch (e) {
      r1 = fmt(e);
    }
    try {
      await req.done.timeout(const Duration(seconds: 5));
    } catch (e) {
      r2 = fmt(e);
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final seen1 = stats['bodyBytesServer'];
    await Future<void>.delayed(const Duration(milliseconds: 500));
    print('--- (d2) abort() during body\n  addStream: $r1 (after ${sw.elapsedMilliseconds}ms)\n  done: $r2\n'
        '  server bytes: $seen1 then ${stats['bodyBytesServer']} (400ms later; equal = transfer stopped)');
    c.close(force: true);
    await close();
  }
  {
    final (ss, close) = await server('stallBody');
    final c = HttpClient();
    final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
    req.contentLength = 1;
    req.add([1]);
    final fut = req.close();
    Timer(const Duration(milliseconds: 300), () => req.abort(StateError('cancelled')));
    final sw = Stopwatch()..start();
    String r;
    try {
      await fut.timeout(const Duration(seconds: 5));
      r = 'response?!';
    } catch (e) {
      r = fmt(e);
    }
    print('--- (d3) abort() while waiting for the reply\n  close(): $r after ${sw.elapsedMilliseconds}ms');
    c.close(force: true);
    await close();
  }
  {
    // abort during openUrl: connect to a listening socket whose backlog is not the issue;
    // instead cancel before the connection finishes using a non-routable address.
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final sw = Stopwatch()..start();
    final f = c.openUrl('GET', Uri.parse('http://10.255.255.1:81/'));
    Timer(const Duration(milliseconds: 300), () => c.close(force: true));
    String r;
    try {
      await f.timeout(const Duration(seconds: 5));
      r = 'opened?!';
    } catch (e) {
      r = fmt(e);
    }
    print('--- (d1) client.close(force) while connecting (non-routable address)\n  $r after ${sw.elapsedMilliseconds}ms');
  }
}

Future<void> stalledBody() async {
  final ss = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final closed = Completer<void>();
  ss.listen((s) {
    s.listen((_) {
      s.add('HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n'.codeUnits);
      s.add(Uint8List(1000));
      s.flush();
    }, onError: (_) {}, onDone: () {
      if (!closed.isCompleted) closed.complete();
    });
  });
  final c = HttpClient();
  final r = await (await c.getUrl(Uri.parse('http://127.0.0.1:${ss.port}/'))).close();
  final sw = Stopwatch()..start();
  var got = 0;
  String res = 'completed';
  try {
    await for (final d in r.timeout(const Duration(milliseconds: 500))) {
      got += d.length;
    }
  } catch (e) {
    res = fmt(e);
  }
  var serverSawClose = true;
  await closed.future.timeout(const Duration(seconds: 2), onTimeout: () => serverSawClose = false);
  print('--- (e) stalled GET body with Stream.timeout(500ms)\n  got $got bytes, then: $res after ${sw.elapsedMilliseconds}ms\n'
      '  server saw the socket close within 2s: $serverSawClose');
  c.close(force: true);
  await ss.close();
}

Future<void> main() async {
  print('Dart ${Platform.version}');
  await naive('(a1) 507 right after headers, server keeps reading; client writes 50 MiB', 'early507keep');
  await naive('(a2) 507 right after headers, then server closes the socket', 'early507close');
  await racing('(a3) variant B: abort when done yields; server keeps reading', 'early507keep');
  await racing('(a4) variant B; server closes after replying', 'early507close');
  await naive('(b) server drops the socket after 5 MiB', 'dropMid');
  await shortStream();
  await abortCases();
  await stalledBody();
  exit(0);
}
