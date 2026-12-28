/// Parser for PROPFIND Multi-Status answers (spec `webdav-remote`, design 6.1).
library;

import 'dart:io';

import 'package:xml/xml.dart';

import '../domain/rules/webdav_endpoint.dart';

/// One `response` element.
final class DavEntry {
  const DavEntry(this.segments, this.isDirectory, this.size, this.modified);

  /// The decoded path of the `href`.
  final List<String> segments;
  final bool isDirectory;

  /// Null for folders, and when the server gives none or a bad one.
  final int? size;
  final DateTime? modified;
}

/// A `response` whose own `status` (not a `propstat` one) is not 2xx, for
/// example `HTTP/1.1 404 Not Found` for the whole resource.
final class DavFailedEntry {
  const DavFailedEntry(this.segments, this.status);
  final List<String> segments;
  final int status;
}

final class MultiStatus {
  const MultiStatus(this.entries, this.malformed, [this.failed = const []]);
  final List<DavEntry> entries;

  /// Entries skipped because the `href` could not be decoded.
  final int malformed;

  /// Responses that report a failure for the whole resource. They are not in
  /// [entries].
  final List<DavFailedEntry> failed;
}

const String _dav = 'DAV:';

bool _is(XmlElement e, String local) =>
    e.name.local == local && e.name.namespaceUri == _dav;

Iterable<XmlElement> _kids(XmlElement e, String local) =>
    e.childElements.where((XmlElement c) => _is(c, local));

/// Throws [FormatException] when [body] is not a Multi-Status document.
MultiStatus parseMultiStatus(String body) {
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(body);
  } on XmlException catch (e) {
    throw FormatException('not XML: ${e.message}');
  }
  final XmlElement root = doc.rootElement;
  if (!_is(root, 'multistatus')) {
    throw const FormatException('not a multistatus answer');
  }
  final List<DavEntry> out = <DavEntry>[];
  final List<DavFailedEntry> failed = <DavFailedEntry>[];
  int malformed = 0;
  for (final XmlElement r in _kids(root, 'response')) {
    final Iterable<XmlElement> hrefs = _kids(r, 'href');
    if (hrefs.isEmpty) continue;
    final String href = hrefs.first.innerText.trim();
    if (href.isEmpty) continue;
    final List<String>? segs = decodeHref(href);
    if (segs == null) {
      malformed++;
      continue;
    }
    final Iterable<XmlElement> own = _kids(r, 'status');
    if (own.isNotEmpty) {
      final int? code = _statusCode(own.first.innerText);
      if (code == null || code < 200 || code > 299) {
        failed.add(DavFailedEntry(segs, code ?? 0));
        continue;
      }
    }
    bool isDir = false;
    int? size;
    DateTime? modified;
    for (final XmlElement ps in _kids(r, 'propstat')) {
      final Iterable<XmlElement> st = _kids(ps, 'status');
      if (st.isNotEmpty && !st.first.innerText.contains(' 200')) continue;
      for (final XmlElement prop in _kids(ps, 'prop')) {
        for (final XmlElement p in prop.childElements) {
          if (p.name.namespaceUri != _dav) continue;
          switch (p.name.local) {
            case 'resourcetype':
              if (_kids(p, 'collection').isNotEmpty) isDir = true;
            case 'getcontentlength':
              final int? n = int.tryParse(p.innerText.trim());
              if (n != null && n >= 0) size = n;
            case 'getlastmodified':
              modified = _date(p.innerText.trim());
          }
        }
      }
    }
    out.add(DavEntry(segs, isDir, isDir ? null : size, modified));
  }
  return MultiStatus(out, malformed, failed);
}

/// The code of a status line such as `HTTP/1.1 404 Not Found`.
int? _statusCode(String line) {
  final List<String> parts = line.trim().split(RegExp(r'\s+'));
  return parts.length < 2 ? null : int.tryParse(parts[1]);
}

DateTime? _date(String s) {
  if (s.isEmpty) return null;
  try {
    return HttpDate.parse(s);
  } catch (_) {
    return DateTime.tryParse(s)?.toUtc();
  }
}
