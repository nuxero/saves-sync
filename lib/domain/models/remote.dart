import 'package:meta/meta.dart';

import '../rules/webdav_endpoint.dart';
import 'certificate.dart';
import 'json_helpers.dart';

enum RemoteType { webdav, storageFolder }

/// An external location. Holds no password: passwords live in the secret store,
/// keyed by [id].
@immutable
sealed class Remote {
  /// Stable ID that games refer to.
  final String id;

  /// User-visible name.
  final String name;

  const Remote({required this.id, required this.name});

  RemoteType get type;

  Remote copyWith({String? name});

  Map<String, Object?> toJson();

  factory Remote.fromJson(Map<String, Object?> json) {
    final String type = requireString(json, 'type');
    switch (type) {
      case 'webdav':
        return WebDavRemote(
          id: requireString(json, 'id'),
          name: requireString(json, 'name'),
          url: requireString(json, 'url'),
          basePath: optionalString(json, 'basePath'),
          username: requireString(json, 'username'),
          plainHttpConfirmedFor: optionalString(json, 'plainHttpConfirmedFor'),
          trustedCertificate: json['trustedCertificate'] == null
              ? null
              : CertificatePin.fromJson(
                  asObject(json['trustedCertificate'], 'trustedCertificate'),
                ),
        );
      case 'storageFolder':
        return StorageFolderRemote(
          id: requireString(json, 'id'),
          name: requireString(json, 'name'),
          folder: requireString(json, 'folder'),
        );
      default:
        throw FormatException('Unknown remote type "$type"');
    }
  }
}

final class WebDavRemote extends Remote {
  final String url;
  final String? basePath;
  final String username;

  /// The origin of the `http://` address the user confirmed to use without
  /// encryption (R2.6). Counts only while [url] has this origin.
  final String? plainHttpConfirmedFor;

  /// The certificate the user trusted for this remote (R2.8). Counts only
  /// while [url] is `https://` with the pin's origin.
  final CertificatePin? trustedCertificate;

  const WebDavRemote({
    required super.id,
    required super.name,
    required this.url,
    this.basePath,
    required this.username,
    this.plainHttpConfirmedFor,
    this.trustedCertificate,
  });

  @override
  RemoteType get type => RemoteType.webdav;

  /// `scheme://host:port` of [url], or null when it does not parse.
  String? get origin => webDavOrigin(url);

  bool get isPlainHttp => origin?.startsWith('http://') ?? false;

  /// [url] is `http://` and the user confirmed this origin.
  bool get plainHttpConfirmed =>
      isPlainHttp && origin != null && origin == plainHttpConfirmedFor;

  /// The pin that applies to [url], or null.
  CertificatePin? get activePin {
    final CertificatePin? p = trustedCertificate;
    final String? o = origin;
    if (p == null || o == null || isPlainHttp) return null;
    return p.origin == o ? p : null;
  }

  /// Records that the user accepts `http://` for the current address. Does
  /// nothing for an `https://` address.
  WebDavRemote confirmPlainHttp() =>
      isPlainHttp ? _with(plainHttpConfirmedFor: origin) : this;

  /// Pins [presented] for the current address. Throws [StateError] for an
  /// `http://` address or one that does not parse.
  WebDavRemote trustCertificate(CertificateInfo presented) {
    final String? o = origin;
    if (o == null || isPlainHttp) {
      throw StateError('A certificate can only be trusted for https://');
    }
    return _with(trustedCertificate: CertificatePin.of(presented, origin: o));
  }

  WebDavRemote withoutTrustedCertificate() => _with(clearPin: true);

  /// A changed [url] keeps the confirmation and the pin only when the old and
  /// the new address have the same origin and it is the one they were given
  /// for (decision D4). A stale field never becomes active by an edit.
  @override
  WebDavRemote copyWith({
    String? name,
    String? url,
    String? basePath,
    String? username,
  }) {
    final String nextUrl = url ?? this.url;
    final String? nextOrigin = webDavOrigin(nextUrl);
    final bool sameOrigin = nextOrigin != null && nextOrigin == origin;
    final CertificatePin? pin = trustedCertificate;
    return WebDavRemote(
      id: id,
      name: name ?? this.name,
      url: nextUrl,
      basePath: basePath ?? this.basePath,
      username: username ?? this.username,
      plainHttpConfirmedFor: sameOrigin && nextOrigin == plainHttpConfirmedFor
          ? plainHttpConfirmedFor
          : null,
      trustedCertificate: sameOrigin && pin != null && pin.origin == nextOrigin
          ? pin
          : null,
    );
  }

  WebDavRemote _with({
    String? plainHttpConfirmedFor,
    CertificatePin? trustedCertificate,
    bool clearPin = false,
  }) => WebDavRemote(
    id: id,
    name: name,
    url: url,
    basePath: basePath,
    username: username,
    plainHttpConfirmedFor: plainHttpConfirmedFor ?? this.plainHttpConfirmedFor,
    trustedCertificate: clearPin
        ? null
        : trustedCertificate ?? this.trustedCertificate,
  );

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'type': 'webdav',
    'name': name,
    'url': url,
    'basePath': basePath,
    'username': username,
    'plainHttpConfirmedFor': plainHttpConfirmedFor,
    'trustedCertificate': trustedCertificate?.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is WebDavRemote &&
      other.id == id &&
      other.name == name &&
      other.url == url &&
      other.basePath == basePath &&
      other.username == username &&
      other.plainHttpConfirmedFor == plainHttpConfirmedFor &&
      other.trustedCertificate == trustedCertificate;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    url,
    basePath,
    username,
    plainHttpConfirmedFor,
    trustedCertificate,
  );

  @override
  String toString() => 'WebDavRemote($id, $name, $url)';
}

final class StorageFolderRemote extends Remote {
  /// Opaque locator: a path on Linux, a tree URI on Android.
  final String folder;

  const StorageFolderRemote({
    required super.id,
    required super.name,
    required this.folder,
  });

  @override
  RemoteType get type => RemoteType.storageFolder;

  @override
  StorageFolderRemote copyWith({String? name, String? folder}) =>
      StorageFolderRemote(
        id: id,
        name: name ?? this.name,
        folder: folder ?? this.folder,
      );

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'type': 'storageFolder',
    'name': name,
    'folder': folder,
  };

  @override
  bool operator ==(Object other) =>
      other is StorageFolderRemote &&
      other.id == id &&
      other.name == name &&
      other.folder == folder;

  @override
  int get hashCode => Object.hash(id, name, folder);

  @override
  String toString() => 'StorageFolderRemote($id, $name, $folder)';
}
