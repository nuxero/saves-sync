import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
const mib = 1024 * 1024;
Future<void> main() async {
  // Server replies 507 after headers, keeps reading. Client writes 100 MiB at 50ms per MiB (~5 s).
  final ss = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  var seen = 0; var hdr = false; final buf = BytesBuilder();
  ss.listen((s) { s.listen((d) {
    if (!hdr) { buf.add(d); final t = String.fromCharCodes(buf.toBytes()); final i = t.indexOf('\r\n\r\n'); if (i < 0) return; hdr = true; seen = buf.length - i - 4;
      s.add('HTTP/1.1 507 Insufficient Storage\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'.codeUnits); s.flush(); }
    else { seen += d.length; }
  }, onError: (_) {}); });
  final c = HttpClient();
  final req = await c.openUrl('PUT', Uri.parse('http://127.0.0.1:${ss.port}/f'));
  req.contentLength = 100 * mib;
  final sw = Stopwatch()..start();
  req.done.then((r) => print('done fired: ${r.statusCode} at ${sw.elapsedMilliseconds}ms'), onError: (Object e) => print('done error $e'));
  Stream<List<int>> g() async* { for (var i = 0; i < 100; i++) { await Future<void>.delayed(const Duration(milliseconds: 50)); yield Uint8List(mib); } }
  await req.addStream(g());
  print('addStream finished at ${sw.elapsedMilliseconds}ms; server saw ${seen ~/ mib} MiB');
  final r = await req.close();
  print('close(): ${r.statusCode} at ${sw.elapsedMilliseconds}ms');
  exit(0);
}
