/// [FolderAccess] for Android tree URIs, a client of the Kotlin channel in
/// `android/.../saf/` (spec `folder-access`, design sections 4 and 5).
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';

import '../domain/rules/folder_overlap.dart';
import '../platform/folder_access.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';

const String safChannelName = 'dev.hectorzelaya.save_sync/folder_access';

/// Turns a channel error into a [StorageException] (design 5.1).
StorageException mapSafError(PlatformException e) {
  final String message = e.message ?? 'The storage did not answer.';
  switch (e.code) {
    case 'not_found':
      return StorageNotFound(message, cause: e);
    case 'already_exists':
      return StorageAlreadyExists(message, cause: e);
    case 'access_lost_permission':
      return StorageAccessLost(
        message,
        reason: AccessLostReason.permission,
        cause: e,
      );
    case 'access_lost_unavailable':
      return StorageAccessLost(
        message,
        reason: AccessLostReason.unavailable,
        cause: e,
      );
    case 'cancelled':
      return StorageCancelled(message);
    default:
      return StorageOtherError(message, cause: e);
  }
}

class AndroidFolderAccess implements FolderAccess {
  AndroidFolderAccess({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(safChannelName);

  final MethodChannel _channel;

  Future<T?> _call<T>(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw mapSafError(e);
    } on MissingPluginException catch (e) {
      throw StorageOtherError(
        'Folder access is not available in this build.',
        cause: e,
      );
    }
  }

  Map<String, Object?> _args(FolderRef root, [RelPath? path]) =>
      <String, Object?>{
        'root': root.locator,
        if (path != null) 'segments': path.segments,
      };

  FolderEntry _entry(RelPath path, Map<Object?, Object?> m) {
    final bool dir = m['dir'] == true;
    return FolderEntry(
      path: path,
      type: dir ? EntryType.directory : EntryType.file,
      size: dir ? null : (m['size'] as num?)?.toInt(),
    );
  }

  @override
  Future<List<FolderEntry>> list(
    FolderRef root,
    RelPath folder, {
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final List<Object?> rows =
        await _call<List<Object?>>('list', _args(root, folder)) ??
        const <Object?>[];
    // The token may have fired while the native call was running.
    cancel?.throwIfCancelled();
    final List<FolderEntry> out = <FolderEntry>[];
    for (final Object? row in rows) {
      final Map<Object?, Object?> m = row! as Map<Object?, Object?>;
      final String name = m['name']! as String;
      final RelPath child;
      try {
        child = folder.child(name);
      } on ArgumentError {
        throw StorageOtherError(
          folder.isRoot
              ? 'A file name in the folder cannot be used by Save Sync.'
              : 'A file name in "$folder" cannot be used by Save Sync.',
        );
      }
      out.add(_entry(child, m));
    }
    return out;
  }

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) async* {
    final Queue<RelPath> pending = Queue<RelPath>()..add(RelPath.root);
    while (pending.isNotEmpty) {
      cancel?.throwIfCancelled();
      final RelPath folder = pending.removeFirst();
      for (final FolderEntry e in await list(root, folder, cancel: cancel)) {
        // The listener may cancel while it handles an entry (FA5.10).
        cancel?.throwIfCancelled();
        yield e;
        if (e.type == EntryType.directory) pending.add(e.path);
      }
    }
    cancel?.throwIfCancelled();
  }

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) async {
    final Map<Object?, Object?>? m = await _call<Map<Object?, Object?>>(
      'stat',
      _args(root, path),
    );
    return m == null ? null : _entry(path, m);
  }

  @override
  Stream<List<int>> openRead(FolderRef root, RelPath file) async* {
    final int handle = (await _call<int>('openRead', _args(root, file)))!;
    try {
      while (true) {
        // One chunk per request: a slow listener slows the reader.
        final Uint8List? chunk = await _call<Uint8List>(
          'read',
          <String, Object?>{'handle': handle},
        );
        if (chunk == null) break;
        yield chunk;
      }
    } finally {
      await _closeQuietly('closeRead', <String, Object?>{'handle': handle});
    }
  }

  Future<void> _closeQuietly(String method, Map<String, Object?> args) async {
    try {
      await _call<Object?>(method, args);
    } on StorageException {
      // The handle is gone or the process is shutting down.
    }
  }

  @override
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  }) async {
    if (file.isRoot) {
      throw const StorageOtherError('Cannot write to the folder itself.');
    }
    final int handle = (await _call<int>('openWrite', <String, Object?>{
      ..._args(root, file),
      'overwrite': overwrite,
    }))!;
    return _SafSink(_call, handle);
  }

  @override
  Future<void> createFolder(FolderRef root, RelPath path) async {
    if (path.isRoot) throw const StorageAlreadyExists('The folder exists.');
    await _call<Object?>('createFolder', _args(root, path));
  }

  @override
  Future<void> rename(FolderRef root, RelPath from, RelPath to) async {
    if (from.isRoot || to.isRoot) {
      throw const StorageOtherError('Cannot rename the folder itself.');
    }
    await _call<Object?>('rename', <String, Object?>{
      'root': root.locator,
      'from': from.segments,
      'to': to.segments,
    });
  }

  @override
  Future<void> delete(FolderRef root, RelPath path) async {
    if (path.isRoot) {
      throw const StorageOtherError('Cannot delete the folder itself.');
    }
    await _call<Object?>('delete', _args(root, path));
  }

  @override
  Future<int?> freeSpace(FolderRef root) async {
    final num? n = await _call<num>('freeSpace', _args(root));
    return n?.toInt();
  }

  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) async =>
      compareTreeUris(a.locator, b.locator);
}

typedef _Call = Future<T?> Function<T>(String, Map<String, Object?>);

class _SafSink implements ByteSink {
  _SafSink(this._call, this._handle);

  final _Call _call;
  final int _handle;
  Future<void> _tail = Future<void>.value();
  StorageException? _error;
  bool _closed = false;

  @override
  void add(List<int> data) {
    if (_closed) throw StateError('The sink is closed.');
    if (_error != null) return;
    final Uint8List bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _tail = _tail.then((_) async {
      if (_error != null) return;
      try {
        await _call<Object?>('write', <String, Object?>{
          'handle': _handle,
          'bytes': bytes,
        });
      } on StorageException catch (e) {
        _error = e;
      }
    });
  }

  @override
  Future<void> flush() async {
    await _tail;
    final StorageException? e = _error;
    if (e != null) throw e;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    final bool commit = _error == null;
    try {
      await _call<Object?>('closeWrite', <String, Object?>{
        'handle': _handle,
        'commit': commit,
      });
    } on StorageException catch (e) {
      _error ??= e;
    }
    final StorageException? e = _error;
    if (e != null) throw e;
  }
}
