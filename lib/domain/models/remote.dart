import 'package:meta/meta.dart';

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

  const WebDavRemote({
    required super.id,
    required super.name,
    required this.url,
    this.basePath,
    required this.username,
  });

  @override
  RemoteType get type => RemoteType.webdav;

  @override
  WebDavRemote copyWith({
    String? name,
    String? url,
    String? basePath,
    String? username,
  }) => WebDavRemote(
    id: id,
    name: name ?? this.name,
    url: url ?? this.url,
    basePath: basePath ?? this.basePath,
    username: username ?? this.username,
  );

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'type': 'webdav',
    'name': name,
    'url': url,
    'basePath': basePath,
    'username': username,
  };

  @override
  bool operator ==(Object other) =>
      other is WebDavRemote &&
      other.id == id &&
      other.name == name &&
      other.url == url &&
      other.basePath == basePath &&
      other.username == username;

  @override
  int get hashCode => Object.hash(id, name, url, basePath, username);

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
