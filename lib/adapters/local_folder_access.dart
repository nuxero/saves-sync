/// [FolderAccess] for Linux paths (spec `folder-access`, design section 3).
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/rules/folder_overlap.dart';
import '../platform/folder_access.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'free_space.dart';
import 'local_errors.dart';
import 'portal_paths.dart';

/// Read chunk size. At most 1 MiB (FA6.1).
const int localChunkSize = 256 * 1024;

class LocalFolderAccess implements FolderAccess {
  /// [hostPathLookup] resolves Flatpak document portal paths for [compare]. It
  /// defaults to a D-Bus call. [df] and [runtimeDir] exist for tests.
  LocalFolderAccess({this.hostPathLookup, this.df, String? runtimeDir})
    : _runtimeDir = runtimeDir ?? Platform.environment['XDG_RUNTIME_DIR'];

  final HostPathLookup? hostPathLookup;
  final DfRunner? df;
  final String? _runtimeDir;

  // -- paths ----------------------------------------------------------------

  String _rootPath(FolderRef root) {
    final String l = root.locator;
    if (l.isEmpty || l.contains('\u0000') || !p.isAbsolute(l)) {
      throw const StorageOtherError(
        'This folder location is not valid. Pick the folder again.',
      );
    }
    return p.normalize(l);
  }

  String _join(String root, RelPath rel) =>
      rel.isRoot ? root : p.joinAll(<String>[root, ...rel.segments]);

  /// Refuses a path that goes through a symbolic link (FA2.4, FA12.2).
  ///
  /// Every folder on the way to [rel] must be a real folder: a link there
  /// could point outside the root, and an operation through it would read,
  /// write or delete outside. With [includeLast] the last part is checked too
  /// (for [list], which enters it). Otherwise a last part that is a link is
  /// left to the caller: links to files are read through, and `delete` and
  /// `rename` act on the link itself.
  ///
  /// The check runs before the operation, so a link swapped in by another
  /// process in between is not caught; the root is the user's own folder, the
  /// same accepted window as in design 3.6.
  Future<void> _refuseLinksOnPath(
    String root,
    RelPath rel, {
    bool includeLast = false,
  }) async {
    final List<String> segs = rel.segments;
    final int n = includeLast ? segs.length : segs.length - 1;
    String path = root;
    for (int i = 0; i < n; i++) {
      path = p.join(path, segs[i]);
      final FileSystemEntityType t = await FileSystemEntity.type(
        path,
        followLinks: false,
      );
      if (t == FileSystemEntityType.link) {
        throw StorageNotFound(
          'Not found: "${segs.take(i + 1).join('/')}" is a symbolic link to a '
          'folder, which Save Sync does not follow.',
        );
      }
      // Missing or not a folder: the operation reports that itself.
      if (t != FileSystemEntityType.directory) return;
    }
  }

  /// Called when a metadata lookup said "not found". `FileStat.stat` and
  /// `FileSystemEntity.type` say that for every failed lookup, including
  /// EACCES. This repeats the lookup with a call that throws the real error,
  /// and returns normally only when the entry is really missing.
  static Future<void> _confirmMissing(String path) async {
    try {
      await File(path).length();
    } on FileSystemException catch (e) {
      final int? code = e.osError?.errorCode;
      if (code == enoent || code == enotdir) return;
      // A folder answers EISDIR: it exists, so the first lookup was wrong.
      rethrow;
    }
  }

  /// Runs [body], turning file system errors into [StorageException]s.
  Future<T> _guard<T>(
    String root,
    RelPath rel,
    String action,
    Future<T> Function() body,
  ) async {
    try {
      return await body();
    } on FileSystemException catch (e) {
      throw await mapFileSystemException(
        e,
        root: root,
        rel: rel,
        action: action,
      );
    }
  }

  Future<void> _requireRoot(String root) async {
    final AccessLostReason? problem = await rootProblem(root);
    if (problem != null) throw accessLost(problem);
  }

  /// Tails of the operations queued per root, shared by all instances so that
  /// separate adapters on the same folder are ordered too.
  static final Map<String, Future<void>> _rootLocks = <String, Future<void>>{};

  /// Runs [body] after every earlier [_serialized] call for [root].
  static Future<T> _serialized<T>(String root, Future<T> Function() body) {
    final Future<void> previous = _rootLocks[root] ?? Future<void>.value();
    final Completer<void> done = Completer<void>();
    final Future<void> tail = done.future;
    _rootLocks[root] = tail;
    return previous.then((_) => body()).whenComplete(() {
      done.complete();
      if (identical(_rootLocks[root], tail)) _rootLocks.remove(root);
    });
  }

  // -- reading ---------------------------------------------------------------

  @override
  Future<List<FolderEntry>> list(
    FolderRef root,
    RelPath folder, {
    CancelToken? cancel,
  }) async {
    final String r = _rootPath(root);
    cancel?.throwIfCancelled();
    final String dir = _join(r, folder);
    return _guard(r, folder, 'list', () async {
      await _refuseLinksOnPath(r, folder, includeLast: true);
      final List<FolderEntry> out = <FolderEntry>[];
      await for (final FileSystemEntity e in Directory(
        dir,
      ).list(followLinks: false)) {
        cancel?.throwIfCancelled();
        final String name = p.basename(e.path);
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
        // The listing already tells folders, links and other entries apart.
        if (e is Directory) {
          out.add(FolderEntry(path: child, type: EntryType.directory));
          continue;
        }
        // `stat` follows links. A link to a folder (or a broken link) is not
        // listed and never followed (D4); a link to a file is a file.
        final FileStat st = await FileStat.stat(e.path);
        if (st.type == FileSystemEntityType.file) {
          out.add(
            FolderEntry(path: child, type: EntryType.file, size: st.size),
          );
        } else if (st.type == FileSystemEntityType.notFound && e is! Link) {
          // Deleted since the listing, or a lookup that failed (EACCES).
          // Only the first may be skipped: a silent gap would make a walk
          // look complete when it is not.
          await _confirmMissing(e.path);
        }
        // Sockets, pipes and devices are not save data.
      }
      return out;
    });
  }

  @override
  Stream<FolderEntry> walk(FolderRef root, {CancelToken? cancel}) async* {
    final String r = _rootPath(root);
    await _requireRoot(r);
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
  Stream<List<int>> openRead(FolderRef root, RelPath file) async* {
    final String r = _rootPath(root);
    final String path = _join(r, file);
    RandomAccessFile? raf;
    try {
      raf = await _guard(r, file, 'read', () async {
        await _refuseLinksOnPath(r, file);
        return File(path).open();
      });
      while (true) {
        final Uint8List chunk = await _guard(
          r,
          file,
          'read',
          () => raf!.read(localChunkSize),
        );
        if (chunk.isEmpty) break;
        yield chunk;
      }
    } finally {
      await raf?.close();
    }
  }

  // -- writing ---------------------------------------------------------------

  @override
  Future<ByteSink> openWrite(
    FolderRef root,
    RelPath file, {
    bool overwrite = false,
  }) async {
    final String r = _rootPath(root);
    if (file.isRoot) {
      throw const StorageOtherError('Cannot write to the folder itself.');
    }
    final String path = _join(r, file);
    final RandomAccessFile raf = await _guard(r, file, 'write', () async {
      await _refuseLinksOnPath(r, file);
      if (!overwrite) {
        // O_CREAT | O_EXCL: the existence check and the creation are one step.
        // Dart cannot open with O_EXCL, so the file is opened again below;
        // another process replacing it in between is the accepted window of
        // design 3.6.
        await File(path).create(exclusive: true);
        try {
          return await File(path).open(mode: FileMode.writeOnly);
        } catch (_) {
          // Do not leave the empty file this call created.
          try {
            await File(path).delete();
          } on FileSystemException {
            // Best effort; the open error is the one that matters.
          }
          rethrow;
        }
      }
      // Opening follows a link, so a link would be written through, possibly
      // outside the root (FA12.2).
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw StorageOtherError(
          '"$file" is a symbolic link. Save Sync does not write through links.',
        );
      }
      return File(path).open(mode: FileMode.write);
    });
    return _LocalSink(raf, (FileSystemException e) {
      return mapFileSystemException(e, root: r, rel: file, action: 'write');
    });
  }

  @override
  Future<void> createFolder(FolderRef root, RelPath path) async {
    final String r = _rootPath(root);
    final String dir = _join(r, path);
    if (path.isRoot) throw StorageAlreadyExists('"$path" already exists.');
    // `Directory.create` succeeds when the folder exists, so the check and the
    // creation run under the root's lock: two calls in this app cannot both
    // succeed. Another process creating it in between is not caught (design
    // 3.6).
    await _serialized(r, () async {
      await _guard(r, path, 'create', () => _refuseLinksOnPath(r, path));
      if (await FileSystemEntity.type(dir, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StorageAlreadyExists('"$path" already exists.');
      }
      await _guard(r, path, 'create', () => Directory(dir).create());
    });
  }

  @override
  Future<void> rename(FolderRef root, RelPath from, RelPath to) async {
    final String r = _rootPath(root);
    if (from.isRoot || to.isRoot) {
      throw const StorageOtherError('Cannot rename the folder itself.');
    }
    // The destination check and the rename run under the root's lock, so two
    // renames in this app cannot both pass the check and the second replace
    // the first. Another process is the accepted window of design 3.6.
    await _serialized(r, () => _rename(r, from, to));
  }

  Future<void> _rename(String r, RelPath from, RelPath to) async {
    await _guard(r, from, 'rename', () => _refuseLinksOnPath(r, from));
    await _guard(r, to, 'rename', () => _refuseLinksOnPath(r, to));
    final String src = _join(r, from);
    final String dst = _join(r, to);
    final FileSystemEntityType type = await FileSystemEntity.type(
      src,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      await _guard(r, from, 'rename', () => _confirmMissing(src));
      await _requireRoot(r);
      throw StorageNotFound('"$from" does not exist.');
    }
    if (to.segments.length > from.segments.length &&
        _startsWithSegments(to.segments, from.segments)) {
      throw StorageOtherError('Cannot move "$from" into itself.');
    }
    if (await FileSystemEntity.type(dst, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StorageAlreadyExists('"$to" already exists.');
    }
    final RelPath parent = to.parent!;
    if (!parent.isRoot &&
        await FileSystemEntity.type(_join(r, parent)) !=
            FileSystemEntityType.directory) {
      throw StorageNotFound('"$parent" does not exist.');
    }
    await _guard(r, from, 'rename', () async {
      switch (type) {
        case FileSystemEntityType.directory:
          await Directory(src).rename(dst);
        case FileSystemEntityType.link:
          await Link(src).rename(dst);
        default:
          await File(src).rename(dst);
      }
    });
  }

  static bool _startsWithSegments(List<String> a, List<String> prefix) {
    for (int i = 0; i < prefix.length; i++) {
      if (a[i] != prefix[i]) return false;
    }
    return true;
  }

  @override
  Future<void> delete(FolderRef root, RelPath path) async {
    final String r = _rootPath(root);
    if (path.isRoot) {
      throw const StorageOtherError('Cannot delete the folder itself.');
    }
    final String target = _join(r, path);
    await _guard(r, path, 'delete', () => _refuseLinksOnPath(r, path));
    final FileSystemEntityType type = await FileSystemEntity.type(
      target,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      await _guard(r, path, 'delete', () => _confirmMissing(target));
      await _requireRoot(r);
      throw StorageNotFound('"$path" does not exist.');
    }
    await _guard(r, path, 'delete', () async {
      switch (type) {
        case FileSystemEntityType.directory:
          // Deletes links inside as links; does not follow them.
          await Directory(target).delete(recursive: true);
        case FileSystemEntityType.link:
          await Link(target).delete();
        default:
          await File(target).delete();
      }
    });
  }

  // -- queries ---------------------------------------------------------------

  @override
  Future<FolderEntry?> stat(FolderRef root, RelPath path) async {
    final String r = _rootPath(root);
    final String target = _join(r, path);
    try {
      await _guard(r, path, 'read', () => _refuseLinksOnPath(r, path));
    } on StorageNotFound {
      await _requireRoot(r);
      return null;
    }
    final FileStat st = await FileStat.stat(target);
    if (st.type == FileSystemEntityType.notFound) {
      // `stat` also says "not found" when the lookup fails (EACCES on a
      // folder on the way); that must not look like a missing file.
      await _guard(r, path, 'read', () => _confirmMissing(target));
      // The root check tells "missing file" from "lost folder".
      await _requireRoot(r);
      return null;
    }
    if (path.isRoot) await _requireRoot(r);
    if (st.type == FileSystemEntityType.directory) {
      return FolderEntry(path: path, type: EntryType.directory);
    }
    if (st.type == FileSystemEntityType.file) {
      return FolderEntry(path: path, type: EntryType.file, size: st.size);
    }
    return null;
  }

  @override
  Future<int?> freeSpace(FolderRef root) async {
    final String r = _rootPath(root);
    await _requireRoot(r);
    return freeBytesViaDf(r, run: df);
  }

  // -- overlap -----------------------------------------------------------------

  @override
  Future<FolderRelation> compare(FolderRef a, FolderRef b) async {
    final List<String>? ca = await _canonical(a.locator);
    final List<String>? cb = await _canonical(b.locator);
    if (ca == null || cb == null) return FolderRelation.unknown;
    return compareSegments(ca, cb);
  }

  /// Segments of the real path of [locator]: portal paths mapped to the host
  /// path, symbolic links resolved on the part that exists. Null when the app
  /// cannot tell.
  Future<List<String>?> _canonical(String locator) async {
    if (locator.isEmpty ||
        locator.contains('\u0000') ||
        !p.isAbsolute(locator)) {
      return null;
    }
    String current = p.normalize(locator);
    final PortalPath? portal = parsePortalPath(
      current,
      runtimeDir: _runtimeDir,
    );
    if (portal != null) {
      String? host;
      try {
        host = await (hostPathLookup ?? dbusHostPathLookup())(
          portal.documentId,
        );
      } catch (_) {
        host = null;
      }
      if (host == null || !p.isAbsolute(host)) return null;
      current = p.joinAll(<String>[p.normalize(host), ...portal.rest.skip(1)]);
    }
    final List<String> missing = <String>[];
    String probe = current;
    while (true) {
      try {
        final String real = await Directory(probe).resolveSymbolicLinks();
        return <String>[...p.split(real).skip(1), ...missing.reversed];
      } on FileSystemException catch (e) {
        final int? code = e.osError?.errorCode;
        if (code != enoent && code != enotdir) return null;
        final String parent = p.dirname(probe);
        if (parent == probe) return null;
        missing.add(p.basename(probe));
        probe = parent;
      }
    }
  }
}

class _LocalSink implements ByteSink {
  _LocalSink(this._raf, this._map);

  final RandomAccessFile _raf;
  final Future<StorageException> Function(FileSystemException) _map;
  Future<void> _tail = Future<void>.value();
  Object? _error;
  bool _closed = false;

  @override
  void add(List<int> data) {
    if (_closed) throw StateError('The sink is closed.');
    if (_error != null) return;
    final Uint8List bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _tail = _tail.then((_) async {
      if (_error != null) return;
      try {
        await _raf.writeFrom(bytes);
      } catch (e) {
        _error = e;
      }
    });
  }

  Future<void> _throwError() async {
    final Object? e = _error;
    if (e == null) return;
    if (e is FileSystemException) throw await _map(e);
    throw StorageOtherError('Could not write the file.', cause: e);
  }

  @override
  Future<void> flush() async {
    await _tail;
    await _throwError();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    try {
      // fsync: data is on the drive before the app reports success (D6).
      if (_error == null) await _raf.flush();
    } catch (e) {
      _error ??= e;
    }
    try {
      await _raf.close();
    } catch (e) {
      _error ??= e;
    }
    await _throwError();
  }
}
