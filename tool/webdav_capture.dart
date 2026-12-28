// Records what a WebDAV server really answers (spec webdav-compat, design 6).
//
// Sends raw `dart:io` requests, not `WebDavStorage`, so the result shows the
// server and not the client. Reads the same variables as
// test/adapters/webdav_server_test.dart:
//
//   WEBDAV_TEST_URL, WEBDAV_TEST_USER, WEBDAV_TEST_PASSWORD   (required)
//   WEBDAV_TEST_CA            trusted CA file (default: the test CA)
//   WEBDAV_TEST_SYSTEM_TRUST  1: use the system trust store instead
//   WEBDAV_TEST_SERVER_VERSION  written to summary.json
//
// Usage: dart run tool/webdav_capture.dart --out <dir>
//
// The saved files hold no request header, no password and no origin: the
// origin becomes {origin}, the path of WEBDAV_TEST_URL becomes {root}, and
// the random folder name becomes {cap}.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:save_sync/domain/rules/webdav_endpoint.dart';

const String propfindBody =
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:"><d:prop>'
    '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>'
    '</d:prop></d:propfind>';

/// The files of the `list` case, with their sizes. Shared with
/// test/adapters/webdav_answers_test.dart, which expects exactly these.
const Map<String, int> captureFiles = <String, int>{
  'file.sav': 5,
  'empty.sav': 0,
  "a b#c%d (e) 'f' &g;h=@i:j+k~.sav": 3,
  'cafe\u0301.sav': 4, // NFD
  'save 😀.sav': 2,
  'game.part': 6,
  '.hidden.sav': 7,
};
const String captureFolder = 'dir (1) é';

late final Uri root;
late final HttpClient client;
late final String auth;
late final String cap;

Uri urlOf(List<String> segs, {bool collection = false}) {
  final String p = segs.map(encodeSegment).join('/');
  final String base = root.toString();
  return Uri.parse('$base$p${collection && segs.isNotEmpty ? '/' : ''}');
}

final class Answer {
  Answer(this.status, this.headers, this.body);
  final int status;
  final HttpHeaders headers;
  final String body;
}

Future<Answer> send(
  String method,
  Uri url, {
  Map<String, String> headers = const <String, String>{},
  List<int>? body,
  bool chunked = false,
}) async {
  final HttpClientRequest req = await client.openUrl(method, url);
  req.followRedirects = false;
  req.headers.set(HttpHeaders.authorizationHeader, auth);
  req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
  headers.forEach(req.headers.set);
  if (body != null) {
    if (chunked) {
      req.headers.chunkedTransferEncoding = true;
    } else {
      req.contentLength = body.length;
    }
    req.add(body);
  } else {
    req.contentLength = 0;
  }
  if (Platform.environment['CAPTURE_TRACE'] == '1') {
    stderr.writeln('$method ${redact(url.toString())}');
  }
  final HttpClientResponse resp = await req.close();
  final List<int> bytes = <int>[];
  await for (final List<int> c in resp) {
    if (bytes.length < 4 * 1024 * 1024) bytes.addAll(c);
  }
  return Answer(
    resp.statusCode,
    resp.headers,
    utf8.decode(bytes, allowMalformed: true),
  );
}

Future<Answer> propfind(List<String> segs, String depth, {bool slash = true}) =>
    send(
      'PROPFIND',
      urlOf(segs, collection: slash),
      headers: <String, String>{
        'Depth': depth,
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(propfindBody),
    );

Future<int> put(List<String> segs, int size, {bool chunked = false}) async =>
    (await send(
      'PUT',
      urlOf(segs),
      body: List<int>.filled(size, 0x61),
      chunked: chunked,
      headers: const <String, String>{
        'Content-Type': 'application/octet-stream',
      },
    )).status;

Future<int> mkcol(List<String> segs, {bool slash = true}) async =>
    (await send('MKCOL', urlOf(segs, collection: slash))).status;

/// Size of a file as the server reports it, or null.
Future<int?> sizeOf(List<String> segs) async {
  final Answer a = await propfind(segs, '0', slash: false);
  final RegExpMatch? m = RegExp(r'getcontentlength[^>]*>\s*(\d+)\s*<')
      .firstMatch(a.body);
  return m == null ? null : int.parse(m.group(1)!);
}

String _hexClass(int nibble) {
  final String h = nibble.toRadixString(16);
  return h == h.toUpperCase() ? h : '[${h.toUpperCase()}$h]';
}

/// A pattern that matches [segment] in any percent-encoding a server may
/// write: each byte as `%XX` in either case, or an ASCII character as it is.
String _anyEncoding(String segment) {
  final StringBuffer b = StringBuffer();
  for (final int byte in utf8.encode(segment)) {
    final String hex = '%${_hexClass(byte >> 4)}${_hexClass(byte & 15)}';
    final String c = String.fromCharCode(byte);
    if (byte < 128 && c != '/' && c != '%' && byte > 32) {
      b.write('(?:${RegExp.escape(c)}|$hex)');
    } else {
      b.write(hex);
    }
  }
  return b.toString();
}

String redact(String s) => redactWith(s, root: root, cap: cap);

/// Replaces the origin of [root], its path and [cap] with placeholders.
String redactWith(String s, {required Uri root, required String cap}) {
  final String origin = '${root.scheme}://${root.authority}';
  String out = s.replaceAll(origin, '{origin}');
  // Also the origin without a default port, as some servers write it.
  out = out.replaceAll('${root.scheme}://${root.host}', '{origin}');
  // Only where a path starts: at the start of a Location, after `>` in an
  // href, or after the origin. Apache's property namespace
  // `http://apache.org/dav/props/` must stay as it is. The root path is
  // matched by its decoded segments, so `%C3%A9`, `%c3%a9` and a raw `(`
  // all match, while the case of the names themselves still counts.
  final List<String>? segs = decodeHref(root.path);
  if (segs != null && segs.isNotEmpty) {
    final String any = segs.map(_anyEncoding).join('/');
    out = out.replaceAllMapped(
      RegExp('(^|>|\\{origin\\})/$any(?=/|<|"|\$)'),
      (Match m) => '${m[1]}{root}',
    );
  }
  return out.replaceAll(cap, '{cap}');
}

Future<void> main(List<String> args) async {
  final int i = args.indexOf('--out');
  if (i < 0 || i + 1 >= args.length) {
    stderr.writeln('usage: dart run tool/webdav_capture.dart --out <dir>');
    exit(64);
  }
  final Directory out = Directory(args[i + 1])..createSync(recursive: true);
  final Map<String, String> env = Platform.environment;
  final String url = env['WEBDAV_TEST_URL'] ?? '';
  root = Uri.parse(url.endsWith('/') ? url : '$url/');
  final String user = env['WEBDAV_TEST_USER'] ?? 'test';
  final String pw = env['WEBDAV_TEST_PASSWORD'] ?? '';
  auth = 'Basic ${base64.encode(utf8.encode('$user:$pw'))}';
  client = env['WEBDAV_TEST_SYSTEM_TRUST'] == '1' || root.scheme == 'http'
      ? HttpClient()
      : HttpClient(
          context: SecurityContext(withTrustedRoots: false)
            ..setTrustedCertificates(
              env['WEBDAV_TEST_CA'] ?? 'test/fixtures/webdav/ca.pem',
            ),
        );
  cap = 'cap-${Random().nextInt(1 << 30).toRadixString(16)}';

  final Map<String, Object?> summary = <String, Object?>{
    'server': env['WEBDAV_TEST_SERVER'] ?? 'unknown',
    'version': env['WEBDAV_TEST_SERVER_VERSION'] ?? 'unknown',
  };
  final Map<String, Object?> cases = <String, Object?>{};
  summary['cases'] = cases;

  void save(String name, Answer a, [Map<String, Object?> extra = const {}]) {
    final String? loc = a.headers.value(HttpHeaders.locationHeader);
    cases[name] = <String, Object?>{
      'status': a.status,
      if (loc != null) 'location': redact(loc),
      ...extra,
    };
    final File xml = File('${out.path}/$name.xml');
    if (a.status == 207) {
      xml.writeAsStringSync(redact(a.body));
    } else if (xml.existsSync()) {
      // A file from an earlier capture would describe another run.
      xml.deleteSync();
    }
  }

  // Layout.
  final List<String> c = <String>[cap];
  final int made = await mkcol(c);
  if (made != 201) {
    stderr.writeln('MKCOL of the capture folder answered $made');
    exit(1);
  }
  try {
    final Map<String, Object?> puts = <String, Object?>{};
    for (final MapEntry<String, int> f in captureFiles.entries) {
      puts[f.key] = await put(<String>[...c, f.key], f.value);
    }
    cases['put-layout'] = puts;
    cases['mkcol-sub'] = <String, Object?>{
      'status': await mkcol(<String>[...c, captureFolder]),
    };
    await put(<String>[...c, captureFolder, 'inner.sav'], 1);

    save('list', await propfind(c, '1'));
    save(
      'stat-folder-slash',
      await propfind(<String>[...c, captureFolder], '0'),
    );
    save(
      'stat-folder-noslash',
      await propfind(<String>[...c, captureFolder], '0', slash: false),
    );
    save(
      'stat-file',
      await propfind(<String>[...c, 'file.sav'], '0', slash: false),
    );
    save(
      'stat-nfd-file',
      await propfind(<String>[...c, 'cafe\u0301.sav'], '0', slash: false),
    );
    save(
      'stat-missing',
      await propfind(<String>[...c, 'missing.sav'], '0', slash: false),
    );

    cases['mkcol-exists'] = <String, Object?>{
      'status': await mkcol(<String>[...c, captureFolder]),
    };
    cases['mkcol-noslash'] = <String, Object?>{
      'status': await mkcol(<String>[...c, 'noslash'], slash: false),
    };
    cases['mkcol-noparent'] = <String, Object?>{
      'status': await mkcol(<String>[...c, 'nope', 'child']),
    };

    // MOVE onto an existing file and folder with Overwrite: F.
    await put(<String>[...c, 'target.sav'], 9);
    final Answer mf = await send(
      'MOVE',
      urlOf(<String>[...c, 'file.sav']),
      headers: <String, String>{
        'Destination': urlOf(<String>[...c, 'target.sav']).toString(),
        'Overwrite': 'F',
      },
    );
    save('move-exists-file', mf, <String, Object?>{
      'targetSizeAfter': await sizeOf(<String>[...c, 'target.sav']),
      'targetSizeBefore': 9,
    });
    await mkcol(<String>[...c, 'target-dir']);
    final Answer md = await send(
      'MOVE',
      urlOf(<String>[...c, captureFolder], collection: true),
      headers: <String, String>{
        'Destination': urlOf(<String>[
          ...c,
          'target-dir',
        ], collection: true).toString(),
        'Overwrite': 'F',
      },
    );
    final Answer after = await propfind(<String>[...c, captureFolder], '0');
    save('move-exists-folder', md, <String, Object?>{
      'sourceStillThere': after.status == 207,
    });

    // MOVE of a folder without trailing slashes.
    await mkcol(<String>[...c, 'mv-src']);
    final Answer mn = await send(
      'MOVE',
      urlOf(<String>[...c, 'mv-src']),
      headers: <String, String>{
        'Destination': urlOf(<String>[...c, 'mv-dst']).toString(),
        'Overwrite': 'F',
      },
    );
    save('move-folder-noslash', mn);

    // DELETE of a folder without the slash.
    await mkcol(<String>[...c, 'del-dir']);
    save(
      'delete-folder-noslash',
      await send('DELETE', urlOf(<String>[...c, 'del-dir'])),
    );

    // A chunked PUT of 1 MiB: the client never sends one, this is for the table.
    final int chunked = await put(
      <String>[...c, 'chunked.bin'],
      1024 * 1024,
      chunked: true,
    );
    cases['put-chunked'] = <String, Object?>{
      'status': chunked,
      'storedSize': await sizeOf(<String>[...c, 'chunked.bin']),
    };
    cases['put-noparent'] = <String, Object?>{
      'status': await put(<String>[...c, 'nope', 'x.sav'], 1),
    };
    save('get-folder', await send('GET', urlOf(<String>[...c, 'target-dir'])));
    final Answer head = await send('HEAD', urlOf(<String>[...c, 'target.sav']));
    save('head-file', head, <String, Object?>{
      'contentLength': head.headers.contentLength,
    });
    final Answer opt = await send('OPTIONS', urlOf(<String>[]));
    save('options', opt, <String, Object?>{
      'dav': opt.headers['dav']?.join(', '),
      'allow': opt.headers['allow']?.join(', '),
    });
    final String? server = opt.headers['server']?.join(', ');
    if (server != null) summary['serverHeader'] = redact(server);
  } finally {
    final Answer d = await send('DELETE', urlOf(c, collection: true));
    cases['cleanup'] = <String, Object?>{'status': d.status};
    client.close(force: true);
  }
  File('${out.path}/summary.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(summary)}\n',
  );
  stdout.writeln('wrote ${out.path}');
}
