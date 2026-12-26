/// Flatpak document portal paths (design 3.4).
library;

import 'dart:convert';

import 'package:dbus/dbus.dart';
import 'package:path/path.dart' as p;

/// A path below the document portal mount: `<mount>/<id>/<name>/<rest...>`.
final class PortalPath {
  final String documentId;

  /// Everything after the id. `rest.first` is the document's own name.
  final List<String> rest;
  const PortalPath(this.documentId, this.rest);
}

final RegExp _documentId = RegExp(r'^[0-9A-Za-z]{1,64}$');

bool _startsWith(List<String> parts, List<String> prefix) {
  if (parts.length < prefix.length) return false;
  for (int i = 0; i < prefix.length; i++) {
    if (parts[i] != prefix[i]) return false;
  }
  return true;
}

/// Parses [path] when it is below the document portal mount, else null.
/// [runtimeDir] is `XDG_RUNTIME_DIR` when known. Needs an id and a name.
PortalPath? parsePortalPath(String path, {String? runtimeDir}) {
  if (!p.isAbsolute(path)) return null;
  final List<String> parts = p.split(p.normalize(path));
  // parts[0] is '/'.
  final List<String> mounts = <String>[
    if (runtimeDir != null && runtimeDir.isNotEmpty)
      p.normalize(p.join(runtimeDir, 'doc')),
    '/run/flatpak/doc',
  ];
  int? mountLength;
  for (final String m in mounts) {
    final List<String> ms = p.split(m);
    if (_startsWith(parts, ms)) mountLength = ms.length;
  }
  // /run/user/<uid>/doc
  if (mountLength == null &&
      parts.length >= 5 &&
      parts[1] == 'run' &&
      parts[2] == 'user' &&
      int.tryParse(parts[3]) != null &&
      parts[4] == 'doc') {
    mountLength = 5;
  }
  if (mountLength == null || parts.length < mountLength + 2) return null;
  final String id = parts[mountLength];
  if (!_documentId.hasMatch(id)) return null;
  return PortalPath(id, parts.sublist(mountLength + 1));
}

/// Returns the host path of a document, or null when it cannot be found.
typedef HostPathLookup = Future<String?> Function(String documentId);

/// Asks `org.freedesktop.portal.Documents.Info` on the session bus. [connect]
/// exists for tests.
HostPathLookup dbusHostPathLookup({DBusClient Function()? connect}) {
  return (String documentId) async {
    DBusClient? client;
    try {
      // No session bus (for example outside a desktop session) throws here.
      client = (connect ?? DBusClient.session)();
      final DBusRemoteObject portal = DBusRemoteObject(
        client,
        name: 'org.freedesktop.portal.Documents',
        path: DBusObjectPath('/org/freedesktop/portal/documents'),
      );
      final DBusMethodSuccessResponse r = await portal
          .callMethod('org.freedesktop.portal.Documents', 'Info', <DBusValue>[
            DBusString(documentId),
          ], replySignature: DBusSignature('aya{sas}'))
          .timeout(const Duration(seconds: 5));
      final List<int> bytes = r.returnValues[0].asByteArray().toList();
      // The path is a NUL-terminated byte string.
      while (bytes.isNotEmpty && bytes.last == 0) {
        bytes.removeLast();
      }
      if (bytes.isEmpty) return null;
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    } finally {
      try {
        await client?.close();
      } catch (_) {
        // Nothing left to clean up.
      }
    }
  };
}
