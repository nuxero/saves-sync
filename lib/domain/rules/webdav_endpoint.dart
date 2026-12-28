/// Server URL and base path rules for WebDAV remotes (spec `webdav-remote`,
/// design 4, and `webdav-tls`, design 4.1). Pure functions, so the remote form
/// can reuse them (R2.3).
library;

import 'dart:convert';

import 'package:meta/meta.dart';

/// A checked server address and base path.
@immutable
final class WebDavEndpoint {
  /// `https://host[:port]/path/` or `http://…`. The path is kept as the user
  /// typed it, percent-encoding included, and always ends with `/`.
  final Uri root;

  /// Decoded base path segments. Plain text, never percent-encoded.
  final List<String> basePath;

  const WebDavEndpoint._(this.root, this.basePath);

  /// The address is `http://`: the password and the data travel unencrypted.
  /// The remote must hold a confirmation before anything is sent (R2.6).
  bool get isPlainHttp => root.scheme == 'http';

  /// `scheme://host:port` of [root] (see [webDavOrigin]).
  String get origin => _originOf(root);

  /// Decoded segments of the root path, followed by the base path. Used to
  /// compare the `href`s of a PROPFIND answer with the request.
  List<String> get requestRootSegments => <String>[
    ..._decodeSegments(root.path) ?? const <String>[],
    ...basePath,
  ];

  /// The URL of [segments] below the base path.
  ///
  /// The root of the endpoint is a collection, so its URL always ends with
  /// `/`. Other URLs end with `/` only when [collection] is true.
  Uri urlFor(List<String> segments, {bool collection = false}) {
    final StringBuffer b = StringBuffer(root.path);
    final List<String> all = <String>[...basePath, ...segments];
    for (int i = 0; i < all.length; i++) {
      if (i > 0) b.write('/');
      b.write(encodeSegment(all[i]));
    }
    if (all.isNotEmpty && collection) b.write('/');
    // Built as a string and parsed, so Dart does not encode it again.
    return Uri.parse('${root.scheme}://${root.authority}$b');
  }

  @override
  bool operator ==(Object other) =>
      other is WebDavEndpoint &&
      other.root == root &&
      other.basePath.length == basePath.length &&
      Iterable<int>.generate(basePath.length)
          .every((int i) => basePath[i] == other.basePath[i]);

  @override
  int get hashCode => Object.hash(root, Object.hashAll(basePath));

  @override
  String toString() => 'WebDavEndpoint(${root.authority}${root.path})';
}

sealed class EndpointResult {
  const EndpointResult();
}

final class EndpointValid extends EndpointResult {
  final WebDavEndpoint endpoint;
  const EndpointValid(this.endpoint);
}

final class EndpointInvalid extends EndpointResult {
  /// Plain language, with the action the user can take.
  final String message;
  const EndpointInvalid(this.message);
}

/// Checks the server URL and the optional base path of a WebDAV remote.
EndpointResult parseWebDavEndpoint(String url, String? basePath) {
  final String text = url.trim();
  if (text.isEmpty) {
    return const EndpointInvalid('Enter the address of the server.');
  }
  final int schemeEnd = text.indexOf('://');
  if (schemeEnd < 0) {
    return const EndpointInvalid(
      'The address must start with https://, for example '
      'https://dav.example.com (or http:// for a server without encryption).',
    );
  }
  final String scheme = text.substring(0, schemeEnd).toLowerCase();
  if (scheme != 'https' && scheme != 'http') {
    return const EndpointInvalid(
      'The address must start with https:// (or http:// for a server '
      'without encryption).',
    );
  }
  final Uri? uri = Uri.tryParse(text);
  if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
    return const EndpointInvalid(
      'The address is not valid. Check it for typing mistakes.',
    );
  }
  // Only the authority can carry credentials. `@` in the path is a normal
  // character, for example `/files/alice@example.com/`. The raw text is
  // checked too, because `https://@host/` has an empty user info.
  final String rest = text.substring(schemeEnd + 3);
  final int authorityEnd = rest.indexOf(RegExp('[/?#]'));
  final String authority = authorityEnd < 0
      ? rest
      : rest.substring(0, authorityEnd);
  if (uri.userInfo.isNotEmpty || authority.contains('@')) {
    return const EndpointInvalid(
      'Do not put the user name or password in the address. '
      'Use the user name and password fields.',
    );
  }
  if (uri.hasQuery || uri.hasFragment) {
    return const EndpointInvalid(
      'The address must not contain "?" or "#". Remove everything after them.',
    );
  }
  String path = uri.path;
  if (path.isEmpty) path = '/';
  if (!path.endsWith('/')) path = '$path/';

  final List<String> base = <String>[];
  if (basePath != null) {
    for (final String s in basePath.split('/')) {
      if (s.isEmpty) continue;
      if (s == '.' || s == '..') {
        return const EndpointInvalid(
          'The base path must not contain "." or ".." parts.',
        );
      }
      if (s.contains('\u0000') || s.contains('\\')) {
        return const EndpointInvalid(
          'The base path contains a character that is not allowed.',
        );
      }
      base.add(s);
    }
  }
  return EndpointValid(
    WebDavEndpoint._(Uri.parse('$scheme://${uri.authority}$path'), base),
  );
}

/// `scheme://host:port` of a server address: scheme and host in lower case,
/// the default port (443, 80) written out, an IPv6 host in brackets. Null when
/// [url] is not an `https://` or `http://` address with a host.
///
/// A confirmation of `http://` and a pinned certificate count only while the
/// remote's address keeps this origin (spec `webdav-tls`, decision D4).
String? webDavOrigin(String url) {
  final Uri? u = Uri.tryParse(url.trim());
  if (u == null || u.host.isEmpty) return null;
  final String scheme = u.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  return _originOf(u);
}

String _originOf(Uri u) {
  final String host = u.host.toLowerCase();
  final String h = host.contains(':') ? '[$host]' : host;
  return '${u.scheme.toLowerCase()}://$h:${u.port}';
}

/// Encodes one name as one URL path segment: every byte except
/// `A-Z a-z 0-9 - . _ ~` becomes `%XX` (upper-case hex) of its UTF-8 form.
String encodeSegment(String name) {
  const String hex = '0123456789ABCDEF';
  final StringBuffer b = StringBuffer();
  for (final int c in utf8.encode(name)) {
    final bool keep =
        (c >= 0x41 && c <= 0x5A) ||
        (c >= 0x61 && c <= 0x7A) ||
        (c >= 0x30 && c <= 0x39) ||
        c == 0x2D ||
        c == 0x2E ||
        c == 0x5F ||
        c == 0x7E;
    if (keep) {
      b.writeCharCode(c);
    } else {
      b
        ..write('%')
        ..write(hex[c >> 4])
        ..write(hex[c & 15]);
    }
  }
  return b.toString();
}

final RegExp _absolute = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*');

/// Decodes the path of a PROPFIND `href` into segments, or null when it is
/// malformed (a bad percent sequence, or bytes that are not UTF-8).
///
/// An absolute URL contributes only its path. Empty segments are dropped, so
/// a trailing slash and a doubled slash make no difference. `+` stays a plus.
List<String>? decodeHref(String href) {
  String s = href.trim();
  final Match? m = _absolute.firstMatch(s);
  if (m != null) s = s.substring(m.end);
  final int cut = s.indexOf(RegExp(r'[?#]'));
  if (cut >= 0) s = s.substring(0, cut);
  return _decodeSegments(s);
}

List<String>? _decodeSegments(String path) {
  final List<String> out = <String>[];
  for (final String raw in path.split('/')) {
    if (raw.isEmpty) continue;
    final String? d = _decodeSegment(raw);
    if (d == null) return null;
    out.add(d);
  }
  return out;
}

String? _decodeSegment(String raw) {
  final List<int> bytes = <int>[];
  final List<int> units = raw.codeUnits;
  int i = 0;
  while (i < units.length) {
    final int c = units[i];
    if (c == 0x25) {
      if (i + 2 >= units.length) return null;
      final int? h = _hex(units[i + 1]);
      final int? l = _hex(units[i + 2]);
      if (h == null || l == null) return null;
      bytes.add(h * 16 + l);
      i += 3;
    } else {
      // A raw character (not percent-encoded): keep its UTF-8 bytes. Surrogate
      // pairs are joined first so an emoji is one character.
      int rune = c;
      if (c >= 0xD800 && c <= 0xDBFF && i + 1 < units.length) {
        final int d = units[i + 1];
        if (d >= 0xDC00 && d <= 0xDFFF) {
          rune = 0x10000 + ((c - 0xD800) << 10) + (d - 0xDC00);
          i++;
        }
      }
      bytes.addAll(utf8.encode(String.fromCharCode(rune)));
      i++;
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}

int? _hex(int c) {
  if (c >= 0x30 && c <= 0x39) return c - 0x30;
  if (c >= 0x41 && c <= 0x46) return c - 0x41 + 10;
  if (c >= 0x61 && c <= 0x66) return c - 0x61 + 10;
  return null;
}
