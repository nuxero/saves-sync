// Spike for spec webdav-tls, design 11 point 1.
//
// How does dart:io's HttpClient.badCertificateCallback behave? Run from the
// repository root:
//
//   dart run .kiro/specs/webdav-tls/spike/bad_certificate_callback.dart
//
// Uses the fixtures in test/fixtures/webdav (tool/make_webdav_test_certs.py).
// Each case prints what was seen; the findings are written up in design.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/dart.dart';

const String dir = 'test/fixtures/webdav';

String sha256Hex(List<int> der) => const DartSha256()
    .hashSync(der)
    .bytes
    .map((int b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

String fixtureSha(String stem) =>
    File('$dir/$stem.sha256').readAsStringSync().trim();

Future<HttpServer> serve(String stem, {int port = 0}) async {
  final SecurityContext ctx = SecurityContext(withTrustedRoots: false)
    ..useCertificateChain('$dir/$stem.pem')
    ..usePrivateKey('$dir/$stem.key');
  final HttpServer s = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    port,
    ctx,
  );
  s.listen((HttpRequest r) async {
    r.response.write('ok');
    await r.response.close();
  });
  return s;
}

final class Seen {
  final List<String> calls = <String>[];
}

HttpClient client({
  required bool systemRoots,
  bool trustTestCa = false,
  required Seen seen,
  required bool Function(String sha) accept,
}) {
  final SecurityContext? ctx = trustTestCa
      ? (SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates('$dir/ca.pem'))
      : systemRoots
      ? null
      : SecurityContext(withTrustedRoots: false);
  final HttpClient c = HttpClient(context: ctx);
  c.badCertificateCallback = (X509Certificate cert, String host, int port) {
    final String sha = sha256Hex(cert.der);
    seen.calls.add(
      '${cert.subject} | issuer ${cert.issuer} | $host:$port | $sha',
    );
    return accept(sha);
  };
  return c;
}

Future<String> get(HttpClient c, int port) async {
  try {
    final HttpClientRequest rq = await c.getUrl(
      Uri.parse('https://127.0.0.1:$port/'),
    );
    final HttpClientResponse rs = await rq.close();
    final String body = await rs.transform(utf8.decoder).join();
    return 'HTTP ${rs.statusCode} $body';
  } catch (e) {
    return 'ERROR ${e.runtimeType}: $e';
  }
}

String stemOf(String sha) {
  for (final String s in <String>[
    'ca',
    'server',
    'other_server',
    'expired_server',
    'wrong_host_server',
    'self_signed',
    'self_signed_renewed',
    'self_signed_expired',
  ]) {
    if (fixtureSha(s) == sha) return s;
  }
  return '?';
}

void report(String title, Seen seen, String result) {
  stdout.writeln('--- $title');
  stdout.writeln('    result: $result');
  stdout.writeln('    callback calls: ${seen.calls.length}');
  for (final String c in seen.calls) {
    stdout.writeln('      $c  => fixture ${stemOf(c.split(' | ').last)}');
  }
}

Future<void> main() async {
  // (a) Which certificate does the callback get?
  for (final String stem in <String>['self_signed', 'other_server']) {
    final HttpServer s = await serve(stem);
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: true,
      seen: seen,
      accept: (_) => false,
    );
    report(
      '(a)+(e) system roots, server $stem, callback false',
      seen,
      await get(c, s.port),
    );
    c.close(force: true);
    await s.close(force: true);
  }

  // (b) Calls per handshake when the callback says true.
  for (final String stem in <String>[
    'self_signed',
    'self_signed_expired',
    'other_server',
  ]) {
    final HttpServer s = await serve(stem);
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: true,
      seen: seen,
      accept: (_) => true,
    );
    final String first = await get(c, s.port);
    report('(b) system roots, server $stem, callback true', seen, first);
    c.close(force: true);
    await s.close(force: true);
  }

  // (c) No roots: does the callback run for a certificate the test CA signs?
  {
    final HttpServer s = await serve('server');
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: false,
      seen: seen,
      accept: (String sha) => sha == fixtureSha('server'),
    );
    report(
      '(c) no roots, server server, pin server',
      seen,
      await get(c, s.port),
    );
    c.close(force: true);
    await s.close(force: true);
  }

  // (d) Test CA trusted: expired and wrong host.
  for (final String stem in <String>['expired_server', 'wrong_host_server']) {
    final HttpServer s = await serve(stem);
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: false,
      trustTestCa: true,
      seen: seen,
      accept: (_) => false,
    );
    report('(d) test CA trusted, server $stem', seen, await get(c, s.port));
    c.close(force: true);
    await s.close(force: true);
  }

  // (f) + (g) Pin self_signed, then the server restarts on the same port with
  // self_signed_renewed. Same client, kept alive.
  {
    HttpServer s = await serve('self_signed');
    final int port = s.port;
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: false,
      seen: seen,
      accept: (String sha) => sha == fixtureSha('self_signed'),
    )..idleTimeout = const Duration(seconds: 30);
    final String r1 = await get(c, port);
    final String r2 = await get(c, port);
    report(
      '(f) pin self_signed, two requests on one client',
      seen,
      '$r1 / $r2',
    );
    seen.calls.clear();
    await s.close(force: true);
    s = await serve('self_signed_renewed', port: port);
    final String r3 = await get(c, port);
    final String r3b = await get(c, port);
    report(
      '(f)+(g) after restart with self_signed_renewed, same client, '
          'two requests',
      seen,
      '$r3 / $r3b',
    );
    seen.calls.clear();
    await s.close(force: true);
    s = await serve('self_signed', port: port);
    final String r4 = await get(c, port);
    report('(g) after restart back to self_signed', seen, r4);
    c.close(force: true);
    await s.close(force: true);
  }

  // Parallel handshakes: four requests at once to a rejected server.
  {
    final HttpServer s = await serve('self_signed');
    final Seen seen = Seen();
    final HttpClient c = client(
      systemRoots: true,
      seen: seen,
      accept: (_) => false,
    );
    final List<String> rs = await Future.wait(
      List<Future<String>>.generate(4, (_) => get(c, s.port)),
    );
    report('parallel: 4 requests, callback false', seen, rs.join(' / '));
    c.close(force: true);
    await s.close(force: true);
  }

  // The callback throws: what does the request see?
  {
    final HttpServer s = await serve('self_signed');
    final HttpClient c = HttpClient()
      ..badCertificateCallback = (X509Certificate _, String _, int _) =>
          throw StateError('boom');
    stdout.writeln('--- callback throws');
    stdout.writeln('    result: ${await get(c, s.port)}');
    c.close(force: true);
    await s.close(force: true);
  }
}
