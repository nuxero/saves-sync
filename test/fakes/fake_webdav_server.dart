import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:save_sync/domain/rules/webdav_endpoint.dart';

/// How the fake writes its Multi-Status answers (spec `webdav-remote`,
/// design 10.1). Real servers differ in all of these.
enum PropfindStyle {
  /// `<D:multistatus xmlns:D="DAV:">`
  prefixUpperD,

  /// `<d:multistatus xmlns:d="DAV:">`
  prefixLowerD,

  /// `<multistatus xmlns="DAV:">`
  defaultNamespace,
}

/// One request as the server saw it. The Authorization header is not kept.
class RecordedRequest {
  RecordedRequest(this.method, this.path, this.headers);
  final String method;

  /// The raw request path, still percent-encoded.
  final String path;
  final Map<String, String> headers;
  int bodyBytes = 0;
  bool hadValidAuth = false;
  int? statusSent;
  @override
  String toString() => '$method $path';
}

class _Node {
  _Node.dir() : isDir = true, children = <String, _Node>{};
  _Node.file(this.bytes, {int? size})
    : isDir = false,
      children = const <String, _Node>{},
      generatedSize = bytes == null ? size : null;
  final bool isDir;
  Uint8List? bytes;

  /// Set for files that were discarded on upload: GET produces zeros.
  int? generatedSize;
  final Map<String, _Node> children;
  DateTime modified = DateTime.utc(2025, 1, 2, 3, 4, 5);
  int get size => bytes?.length ?? generatedSize ?? 0;
}

/// An in-process HTTPS WebDAV server on loopback, for tests.
///
/// Serves an in-memory tree below [prefix]. Every behavior a real server can
/// show and the client must survive has a switch.
class FakeWebDavServer {
  FakeWebDavServer._(
    this._server,
    this.prefix,
    this.username,
    this.password, {
    required this.plainHttp,
  });

  static const String fixtureDir = 'test/fixtures/webdav';

  /// Starts a server. [cert] is the leaf file stem in `test/fixtures/webdav`.
  /// [plainHttp] serves `http://` without TLS (spec `webdav-tls`).
  static Future<FakeWebDavServer> start({
    String prefix = '/dav',
    String username = 'alice',
    String password = 'pässword:1',
    String cert = 'server',
    bool plainHttp = false,
  }) async {
    final HttpServer s = await _bind(plainHttp ? null : cert, 0);
    final FakeWebDavServer f = FakeWebDavServer._(
      s,
      prefix,
      username,
      password,
      plainHttp: plainHttp,
    );
    s.listen(f._handle);
    return f;
  }

  static Future<HttpServer> _bind(String? cert, int port) {
    if (cert == null) {
      return HttpServer.bind(InternetAddress.loopbackIPv4, port);
    }
    final SecurityContext ctx = SecurityContext(withTrustedRoots: false)
      ..useCertificateChain('$fixtureDir/$cert.pem')
      ..usePrivateKey('$fixtureDir/$cert.key');
    return HttpServer.bindSecure(InternetAddress.loopbackIPv4, port, ctx);
  }

  /// Closes the listener and every connection, and listens again on the same
  /// port with the certificate [cert], keeping the tree and the switches.
  /// Models a server whose certificate was replaced (spec `webdav-tls`).
  Future<void> restart({required String cert}) async {
    final int p = port;
    await _server.close(force: true);
    _server = await _bind(cert, p);
    _server.listen(_handle);
  }

  final bool plainHttp;
  HttpServer _server;
  final String prefix;
  final String username;

  /// Tests may change it to model a password change on the server.
  String password;

  int get port => _server.port;

  /// `https://127.0.0.1:<port><prefix>`, or `http://` for [plainHttp].
  String get url => '${plainHttp ? 'http' : 'https'}://127.0.0.1:$port$prefix';

  /// A client that trusts only the test authority.
  static HttpClient trustingClient() => HttpClient(
    context: SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates('$fixtureDir/ca.pem'),
  );

  final _Node _root = _Node.dir();
  final List<RecordedRequest> requests = <RecordedRequest>[];

  // ---- switches -----------------------------------------------------------

  PropfindStyle style = PropfindStyle.prefixUpperD;
  bool absoluteHrefs = false;
  bool lowerCasePercent = false;
  bool mixedPropstat = false;
  bool reportSize = true;
  bool headReportsSize = true;

  /// Added to every reported file size (the stored bytes stay right).
  int sizeLie = 0;

  /// Hrefs start with this path instead of [prefix].
  String? rewriteBase;

  /// Answer every PROPFIND with this body and status 207, when set.
  String? propfindBody;

  /// Answer PROPFIND with 200 and this body, when set.
  String? propfindPlain200;

  /// Upload bodies are counted and dropped; the file reads back as zeros.
  bool discardUploads = false;

  /// An upload that stops in the middle leaves the part that arrived.
  bool keepPartialUploads = false;

  /// The 401 body repeats the Authorization header, to test it is never read.
  bool echoAuthInErrorBody = false;

  /// Do not require authentication.
  bool noAuth = false;

  /// GET answers use chunked encoding, with no Content-Length.
  bool chunkedDownloads = false;

  /// GET answers claim `Content-Encoding: gzip` over plain bytes.
  bool gzipHeaderOnGet = false;

  // ---- server behaviors found by webdav-compat (design 5, section 13) ----

  /// `MOVE` replaces an existing destination even with `Overwrite: F`, as a
  /// server that ignores the header would (D3).
  bool ignoreOverwrite = false;

  /// A request for a folder without its trailing `/` gets a 301 whose
  /// `Location` is encoded the way Apache `mod_dir` writes it: lower-case
  /// hex, and `( ) ' & ; = @ : +` left as they are (D4).
  bool apacheSlashRedirects = false;

  /// A `PUT` into a missing folder answers 500, as nginx does (F1).
  bool put500WhenParentMissing = false;

  /// `PUT`, `MKCOL` and `MOVE` to a name with this ending answer 400, as
  /// Nextcloud does for `.part` (F2).
  String? refuseNamesEndingWith;

  /// A `Depth: 1` listing leaves out children whose names start with a dot,
  /// as nginx `dav-ext` does (F3). `Depth: 0` and `GET` still find them.
  bool hideDotNames = false;

  /// A redirect sends a 64-byte body, one byte per this delay, to test that
  /// a body that trickles in cannot hold the client (review of webdav-compat).
  Duration? redirectBodyTrickle;

  final List<_Forced> _forced = <_Forced>[];
  final List<_Redirect> _redirects = <_Redirect>[];
  final Set<String> _stall = <String>{};
  _EarlyReply? _early;
  int _activePuts = 0;
  int? _dropPutAfter;
  int? _dropGetAfter;
  int? _stallGetAfter;
  Duration? _delay;

  /// Answer [method] with [code] for [times] requests (or always), after
  /// letting the first [skip] matching requests through.
  /// [pathContains] is matched against the raw request path.
  void forceStatus(
    String method,
    int code, {
    String? pathContains,
    int times = -1,
    int skip = 0,
    String body = '',
  }) => _forced.add(
    _Forced(method, code, pathContains, times, body)..skip = skip,
  );

  void redirect(String method, String pathEquals, String location, int code) =>
      _redirects.add(_Redirect(method, pathEquals, location, code));

  /// Accept [method] and never answer.
  void stall(String method) => _stall.add(method);

  /// Reply to PUT with [code] before the body is read. With [close] the
  /// socket is then closed, as many servers do for 413 and 507.
  void answerPutEarly(int code, {required bool close}) =>
      _early = _EarlyReply(code, close);

  /// Close the socket after this many bytes of a PUT body.
  void dropPutAfter(int bytes) => _dropPutAfter = bytes;

  /// Close the socket after this many bytes of a GET body.
  void dropGetAfter(int bytes) => _dropGetAfter = bytes;

  /// Stop sending in the middle of a GET body, keeping the socket open.
  void stallGetAfter(int bytes) => _stallGetAfter = bytes;

  /// Wait before every answer.
  void delayAnswers(Duration d) => _delay = d;

  void clearFaults() {
    _forced.clear();
    _redirects.clear();
    _stall.clear();
    _early = null;
    _dropPutAfter = null;
    _dropGetAfter = null;
    _stallGetAfter = null;
    _delay = null;
  }

  Future<void> close() => _server.close(force: true);

  // ---- tree helpers for tests --------------------------------------------

  /// Puts a file in the tree, making folders as needed.
  void putFile(List<String> segments, List<int> bytes) {
    _Node n = _root;
    for (int i = 0; i < segments.length - 1; i++) {
      n = n.children.putIfAbsent(segments[i], _Node.dir);
    }
    n.children[segments.last] = _Node.file(Uint8List.fromList(bytes));
  }

  void makeDir(List<String> segments) {
    _Node n = _root;
    for (final String s in segments) {
      n = n.children.putIfAbsent(s, _Node.dir);
    }
  }

  List<int>? fileBytes(List<String> segments) => _find(segments)?.bytes;
  bool exists(List<String> segments) => _find(segments) != null;

  _Node? _find(List<String> segments) {
    _Node? n = _root;
    for (final String s in segments) {
      n = n!.children[s];
      if (n == null) return null;
    }
    return n;
  }

  List<RecordedRequest> requestsOf(String method) =>
      requests.where((RecordedRequest r) => r.method == method).toList();

  // ---- handling -----------------------------------------------------------

  List<String>? _segmentsOf(String rawPath) {
    final List<String>? segs = decodeHref(rawPath);
    final List<String>? pre = decodeHref(prefix);
    if (segs == null || pre == null) return null;
    if (segs.length < pre.length) return null;
    for (int i = 0; i < pre.length; i++) {
      if (segs[i] != pre[i]) return null;
    }
    return segs.sublist(pre.length);
  }

  Future<void> _handle(HttpRequest req) async {
    final Map<String, String> h = <String, String>{};
    req.headers.forEach((String k, List<String> v) {
      if (k.toLowerCase() != 'authorization') h[k.toLowerCase()] = v.join(',');
    });
    final RecordedRequest rec = RecordedRequest(req.method, req.uri.path, h);
    requests.add(rec);
    try {
      if (_delay != null) await Future<void>.delayed(_delay!);
      await _route(req, rec);
    } catch (e) {
      try {
        await _send(req, rec, 500, body: 'fake server error: $e');
      } catch (_) {}
    }
  }

  Future<void> _send(
    HttpRequest req,
    RecordedRequest rec,
    int status, {
    String body = '',
    Map<String, String> headers = const <String, String>{},
    String contentType = 'text/plain; charset=utf-8',
  }) async {
    rec.statusSent = status;
    final List<int> bytes = utf8.encode(body);
    final HttpResponse r = req.response
      ..statusCode = status
      ..contentLength = bytes.length;
    headers.forEach(r.headers.set);
    if (bytes.isNotEmpty) r.headers.set('content-type', contentType);
    r.add(bytes);
    await r.close();
  }

  Future<void> _route(HttpRequest req, RecordedRequest rec) async {
    final String method = req.method;
    if (_stall.contains(method)) {
      await Future<void>.delayed(const Duration(minutes: 5));
      return;
    }
    final String expected =
        'Basic ${base64.encode(utf8.encode('$username:$password'))}';
    final String? auth = req.headers.value('authorization');
    rec.hadValidAuth = auth == expected;
    if (!noAuth && !rec.hadValidAuth) {
      await _send(
        req,
        rec,
        401,
        headers: <String, String>{'www-authenticate': 'Basic realm="fake"'},
        body: echoAuthInErrorBody ? 'You sent: $auth' : 'unauthorized',
      );
      return;
    }
    for (final _Redirect r in _redirects) {
      if (r.method == method && r.pathEquals == req.uri.path) {
        final Duration? trickle = redirectBodyTrickle;
        if (trickle != null) {
          await _drain(req, rec);
          rec.statusSent = r.code;
          final HttpResponse resp = req.response
            ..statusCode = r.code
            ..bufferOutput = false
            ..contentLength = 64;
          resp.headers.set('location', r.location);
          try {
            for (int i = 0; i < 64; i++) {
              resp.add(<int>[0x2e]);
              await resp.flush();
              await Future<void>.delayed(trickle);
            }
            await resp.close();
          } catch (_) {
            // The client went away, as it should.
          }
          return;
        }
        await _send(
          req,
          rec,
          r.code,
          headers: <String, String>{'location': r.location},
        );
        return;
      }
    }
    for (final _Forced f in _forced) {
      if (f.method == method &&
          f.times != 0 &&
          (f.pathContains == null || req.uri.path.contains(f.pathContains!))) {
        if (f.skip > 0) {
          f.skip--;
          continue;
        }
        if (f.times > 0) f.times--;
        await _send(
          req,
          rec,
          f.code,
          body: echoAuthInErrorBody ? 'You sent: $auth ${f.body}' : f.body,
        );
        return;
      }
    }
    final List<String>? segs = _segmentsOf(req.uri.path);
    if (segs == null) {
      await _send(req, rec, 404, body: 'outside the prefix');
      return;
    }
    if (apacheSlashRedirects &&
        segs.isNotEmpty &&
        !req.uri.path.endsWith('/') &&
        method != 'PUT' &&
        method != 'MKCOL' &&
        (_find(segs)?.isDir ?? false)) {
      await _drain(req, rec);
      final List<String> all = <String>[...?decodeHref(prefix), ...segs];
      await _send(
        req,
        rec,
        301,
        headers: <String, String>{
          'location':
              '${plainHttp ? 'http' : 'https'}://127.0.0.1:$port/'
              '${all.map(_apacheEncode).join('/')}/',
        },
      );
      return;
    }
    final String? refused = refuseNamesEndingWith;
    if (refused != null &&
        (method == 'PUT' || method == 'MKCOL' || method == 'MOVE')) {
      final String? dest = req.headers.value('destination');
      final List<String>? target = method == 'MOVE'
          ? (dest == null ? null : _segmentsOf(dest))
          : segs;
      if (target != null &&
          target.isNotEmpty &&
          target.last.endsWith(refused)) {
        await _drain(req, rec);
        await _send(
          req,
          rec,
          400,
          body: '"$refused" is a forbidden file type.',
        );
        return;
      }
    }
    switch (method) {
      case 'PROPFIND':
        await _propfind(req, rec, segs);
      case 'MKCOL':
        await _mkcol(req, rec, segs);
      case 'PUT':
        await _put(req, rec, segs);
      case 'GET':
      case 'HEAD':
        await _get(req, rec, segs);
      case 'MOVE':
        await _move(req, rec, segs);
      case 'DELETE':
        await _delete(req, rec, segs);
      default:
        await _send(req, rec, 405);
    }
  }

  Future<void> _drain(HttpRequest req, RecordedRequest rec) async {
    await for (final List<int> c in req) {
      rec.bodyBytes += c.length;
    }
  }

  Future<void> _mkcol(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    await _drain(req, rec);
    if (segs.isEmpty || _find(segs) != null) {
      await _send(req, rec, 405);
      return;
    }
    final _Node? parent = _find(segs.sublist(0, segs.length - 1));
    if (parent == null || !parent.isDir) {
      await _send(req, rec, 409);
      return;
    }
    parent.children[segs.last] = _Node.dir();
    await _send(req, rec, 201);
  }

  Future<void> _delete(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    await _drain(req, rec);
    // A server finishes handling an aborted upload before it deletes.
    for (int i = 0; i < 200 && _activePuts > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final _Node? n = _find(segs);
    if (segs.isEmpty || n == null) {
      await _send(req, rec, 404);
      return;
    }
    _find(segs.sublist(0, segs.length - 1))!.children.remove(segs.last);
    await _send(req, rec, 204);
  }

  Future<void> _move(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    await _drain(req, rec);
    final _Node? n = _find(segs);
    if (segs.isEmpty || n == null) {
      await _send(req, rec, 404);
      return;
    }
    final String? dest = req.headers.value('destination');
    final List<String>? to = dest == null ? null : _segmentsOf(dest);
    if (to == null || to.isEmpty) {
      await _send(req, rec, 400, body: 'bad destination');
      return;
    }
    final _Node? parent = _find(to.sublist(0, to.length - 1));
    if (parent == null || !parent.isDir) {
      await _send(req, rec, 409);
      return;
    }
    final bool overwrite =
        ignoreOverwrite || req.headers.value('overwrite') != 'F';
    final bool existed = parent.children.containsKey(to.last);
    if (existed && !overwrite) {
      await _send(req, rec, 412);
      return;
    }
    _find(segs.sublist(0, segs.length - 1))!.children.remove(segs.last);
    parent.children[to.last] = n;
    await _send(req, rec, existed ? 204 : 201);
  }

  Future<void> _put(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    final _EarlyReply? early = _early;
    if (early != null) {
      rec.statusSent = early.code;
      final Socket s = await req.response.detachSocket(writeHeaders: false);
      s.add(
        utf8.encode(
          'HTTP/1.1 ${early.code} Early\r\nContent-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      await s.flush();
      if (early.close) {
        s.destroy();
      } else {
        s.listen((List<int> d) => rec.bodyBytes += d.length, onError: (_) {});
      }
      return;
    }
    _activePuts++;
    try {
      await _putBody(req, rec, segs);
    } finally {
      _activePuts--;
    }
  }

  Future<void> _putBody(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    final _Node? parent = segs.isEmpty
        ? null
        : _find(segs.sublist(0, segs.length - 1));
    final BytesBuilder keep = BytesBuilder(copy: false);
    int count = 0;
    final int? drop = _dropPutAfter;
    bool dropped = false;
    try {
      await for (final List<int> c in req) {
        count += c.length;
        rec.bodyBytes = count;
        if (!discardUploads) keep.add(c);
        if (drop != null && count >= drop) {
          dropped = true;
          break;
        }
      }
    } catch (_) {
      // The client went away in the middle of the body.
      if (keepPartialUploads && parent != null && parent.isDir) {
        parent.children[segs.last] = _Node.file(keep.takeBytes());
      }
      return;
    }
    if (dropped) {
      if (keepPartialUploads && parent != null && parent.isDir) {
        parent.children[segs.last] = _Node.file(keep.takeBytes());
      }
      final Socket s = await req.response.detachSocket(writeHeaders: false);
      s.destroy();
      return;
    }
    if (parent == null || !parent.isDir) {
      await _send(req, rec, put500WhenParentMissing ? 500 : 409);
      return;
    }
    final _Node? existing = parent.children[segs.last];
    if (existing != null && existing.isDir) {
      await _send(req, rec, 405);
      return;
    }
    parent.children[segs.last] = discardUploads
        ? _Node.file(null, size: count)
        : _Node.file(keep.takeBytes());
    await _send(req, rec, existing == null ? 201 : 204);
  }

  Future<void> _get(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    final _Node? n = _find(segs);
    if (n == null) {
      await _send(req, rec, 404);
      return;
    }
    if (n.isDir) {
      await _send(req, rec, 405);
      return;
    }
    final bool head = req.method == 'HEAD';
    final int? dropFirst = _dropGetAfter;
    if (!head && dropFirst != null && dropFirst < n.size) {
      final Socket sock = await req.response.detachSocket(writeHeaders: false);
      final List<int> prefix = n.bytes != null
          ? n.bytes!.sublist(0, dropFirst)
          : Uint8List(dropFirst);
      rec.statusSent = 200;
      if (chunkedDownloads) {
        sock.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'
            '${dropFirst.toRadixString(16)}\r\n',
          ),
        );
      } else {
        sock.add(
          utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: ${n.size}\r\n\r\n'),
        );
      }
      sock.add(prefix);
      await sock.flush();
      sock.destroy();
      return;
    }
    final HttpResponse r = req.response
      ..statusCode = 200
      ..bufferOutput = false;
    rec.statusSent = 200;
    r.contentLength = chunkedDownloads ? -1 : n.size;
    if (gzipHeaderOnGet) r.headers.set('content-encoding', 'gzip');
    if (head) {
      if (!headReportsSize) r.contentLength = -1;
      await r.close();
      return;
    }
    final int total = n.size;
    final int? dropAt = _dropGetAfter;
    final int? stallAt = _stallGetAfter;
    final int stopAt = dropAt ?? stallAt ?? total;
    int sent = 0;
    const int step = 1024 * 1024;
    final Uint8List zeros = Uint8List(step);
    while (sent < stopAt) {
      final int len = min(step, stopAt - sent);
      if (n.bytes != null) {
        r.add(n.bytes!.sublist(sent, sent + len));
      } else {
        r.add(len == step ? zeros : Uint8List(len));
      }
      sent += len;
      await r.flush();
    }
    if (dropAt != null && dropAt < total) {
      final Socket s = await r.detachSocket(writeHeaders: false);
      s.destroy();
      return;
    }
    if (stallAt != null && stallAt < total) {
      await Future<void>.delayed(const Duration(minutes: 5));
      return;
    }
    await r.close();
  }

  // ---- PROPFIND -----------------------------------------------------------

  static final RegExp _apacheKeep = RegExp(r"[A-Za-z0-9\-._~()'&;=@:+!*$,]");

  /// How Apache writes a path segment in a `Location` (captured in
  /// test/fixtures/webdav/answers/apache/summary.json).
  static String _apacheEncode(String seg) {
    final StringBuffer b = StringBuffer();
    for (final int byte in utf8.encode(seg)) {
      final String c = String.fromCharCode(byte);
      if (byte < 128 && _apacheKeep.hasMatch(c)) {
        b.write(c);
      } else {
        b.write('%${byte.toRadixString(16).padLeft(2, '0')}');
      }
    }
    return b.toString();
  }

  String _encode(String seg) {
    final String e = encodeSegment(seg);
    return lowerCasePercent
        ? e.replaceAllMapped(RegExp('%[0-9A-F]{2}'), (m) => m[0]!.toLowerCase())
        : e;
  }

  String _href(List<String> segs, bool dir) {
    final List<String> base = rewriteBase != null
        ? (decodeHref(rewriteBase!) ?? <String>[])
        : (decodeHref(prefix) ?? <String>[]);
    final String path =
        '/${<String>[...base, ...segs].map(_encode).join('/')}${dir ? '/' : ''}';
    final String p = path == '//' ? '/' : path;
    return absoluteHrefs ? 'https://127.0.0.1:$port$p' : p;
  }

  Future<void> _propfind(
    HttpRequest req,
    RecordedRequest rec,
    List<String> segs,
  ) async {
    await _drain(req, rec);
    if (propfindPlain200 != null) {
      await _send(
        req,
        rec,
        200,
        body: propfindPlain200!,
        contentType: 'text/html',
      );
      return;
    }
    final _Node? n = _find(segs);
    if (n == null) {
      await _send(req, rec, 404);
      return;
    }
    if (propfindBody != null) {
      await _send(
        req,
        rec,
        207,
        body: propfindBody!,
        contentType: 'application/xml',
      );
      return;
    }
    final String depth = req.headers.value('depth') ?? 'infinity';
    final String ns = switch (style) {
      PropfindStyle.prefixUpperD => 'D:',
      PropfindStyle.prefixLowerD => 'd:',
      PropfindStyle.defaultNamespace => '',
    };
    final String decl = switch (style) {
      PropfindStyle.prefixUpperD => ' xmlns:D="DAV:"',
      PropfindStyle.prefixLowerD => ' xmlns:d="DAV:"',
      PropfindStyle.defaultNamespace => ' xmlns="DAV:"',
    };
    final StringBuffer b = StringBuffer(
      '<?xml version="1.0" encoding="utf-8"?>\n<${ns}multistatus$decl>\n',
    );
    void entry(List<String> s, _Node node) {
      b.writeln(
        '<${ns}response><${ns}href>${_href(s, node.isDir)}</${ns}href>',
      );
      final String rt = node.isDir
          ? '<${ns}resourcetype><${ns}collection/></${ns}resourcetype>'
          : '<${ns}resourcetype/>';
      final String lm =
          '<${ns}getlastmodified>${HttpDate.format(node.modified)}</${ns}getlastmodified>';
      final String len = node.isDir || !reportSize
          ? ''
          : '<${ns}getcontentlength>${node.size + sizeLie}</${ns}getcontentlength>';
      if (mixedPropstat) {
        b.writeln(
          '<${ns}propstat><${ns}prop>$rt</${ns}prop>'
          '<${ns}status>HTTP/1.1 200 OK</${ns}status></${ns}propstat>',
        );
        b.writeln(
          '<${ns}propstat><${ns}prop>$lm$len</${ns}prop>'
          '<${ns}status>HTTP/1.1 200 OK</${ns}status></${ns}propstat>',
        );
        b.writeln(
          '<${ns}propstat><${ns}prop><${ns}getcontentlength/></${ns}prop>'
          '<${ns}status>HTTP/1.1 404 Not Found</${ns}status></${ns}propstat>',
        );
      } else {
        b.writeln(
          '<${ns}propstat><${ns}prop>$rt$lm$len</${ns}prop>'
          '<${ns}status>HTTP/1.1 200 OK</${ns}status></${ns}propstat>',
        );
      }
      b.writeln('</${ns}response>');
    }

    entry(segs, n);
    if (depth != '0' && n.isDir) {
      for (final MapEntry<String, _Node> c in n.children.entries) {
        if (hideDotNames && c.key.startsWith('.')) continue;
        entry(<String>[...segs, c.key], c.value);
      }
    }
    b.write('</${ns}multistatus>');
    await _send(
      req,
      rec,
      207,
      body: b.toString(),
      contentType: 'application/xml; charset=utf-8',
    );
  }
}

class _Forced {
  _Forced(this.method, this.code, this.pathContains, this.times, this.body);
  final String method;
  final int code;
  final String? pathContains;
  int times;
  int skip = 0;
  final String body;
}

class _Redirect {
  _Redirect(this.method, this.pathEquals, this.location, this.code);
  final String method;
  final String pathEquals;
  final String location;
  final int code;
}

class _EarlyReply {
  _EarlyReply(this.code, this.close);
  final int code;
  final bool close;
}
