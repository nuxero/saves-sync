/// WebDAV as a [RemoteStorage] (spec `webdav-remote`, design 6).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/operation_log.dart';
import '../domain/rules/webdav_endpoint.dart';
import '../platform/remote_storage.dart';
import '../platform/secret_store.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'webdav_errors.dart';
import 'webdav_http.dart';
import 'webdav_trust.dart';
import 'webdav_xml.dart';

const int _maxPropfindBytes = 64 * 1024 * 1024;

const String _propfindBody =
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:"><d:prop>'
    '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>'
    '</d:prop></d:propfind>';

final class WebDavStorage implements RemoteStorage {
  /// [remoteId] keys the password in [secrets]. [trust] is the remote's trust
  /// rule (spec `webdav-tls`); `createWebDavStorage` builds it from the saved
  /// remote. [clientFactory] replaces the system trust store, for tests; it
  /// is not used for a pinned remote (WT1.3).
  WebDavStorage({
    required WebDavEndpoint endpoint,
    required String username,
    required String remoteId,
    required SecretStore secrets,
    OperationLog? log,
    HttpClient Function()? clientFactory,
    DavLimits limits = const DavLimits(),
    DavTrust trust = const DavTrust.system(),
  }) : _endpoint = endpoint,
       _log = log,
       _http = DavHttp(
         endpoint: endpoint,
         username: username,
         readPassword: () => secrets.readPassword(remoteId),
         clientFactory: clientFactory,
         limits: limits,
         log: log,
         trust: trust,
       );

  final WebDavEndpoint _endpoint;
  final OperationLog? _log;
  final DavHttp _http;
  bool _sizeUnverifiedLogged = false;

  /// Closes idle connections. Calling it is optional.
  void close() => _http.close();

  String get _host => _endpoint.root.host;

  // ---- helpers ------------------------------------------------------------

  Future<Never> _fail(
    DavResponse r,
    String method, {
    required bool isRoot,
  }) async {
    await r.discard();
    throw await _http.fail(
      method,
      r.status,
      mapStatus(r.status, method, isRoot: isRoot),
    );
  }

  Future<String> _readText(DavResponse r, String method) async {
    try {
      final List<int> bytes = await r.readLimited(
        _maxPropfindBytes,
        host: _host,
      );
      return utf8.decode(bytes, allowMalformed: true);
    } on StorageException catch (e) {
      throw await _http.fail(method, r.status, e);
    }
  }

  Future<MultiStatus> _propfind(
    RelPath path,
    String depth, {
    required bool collection,
    CancelToken? cancel,
    Duration? replyTimeout,
  }) async {
    final DavResponse r = await _http.send(
      'PROPFIND',
      _endpoint.urlFor(path.segments, collection: collection),
      headers: <String, String>{
        'Depth': depth,
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: utf8.encode(_propfindBody),
      cancel: cancel,
      replyTimeout: replyTimeout,
    );
    if (r.status != 207) {
      if (r.status == 404) {
        await r.discard();
        throw _NotThere();
      }
      await _fail(r, 'PROPFIND', isRoot: path.isRoot);
    }
    final String text = await _readText(r, 'PROPFIND');
    final MultiStatus ms;
    try {
      ms = parseMultiStatus(text);
    } on FormatException catch (e) {
      throw await _http.fail(
        'PROPFIND',
        207,
        StorageOtherError(
          'The answer of the server could not be read of the server. '
          'Check the URL of the remote.',
          cause: e,
        ),
      );
    }
    // A server may report the whole resource as missing inside a 207.
    final List<String> self = _requestSegments(path);
    for (final DavFailedEntry f in ms.failed) {
      if (!_sameSegments(f.segments, self)) continue;
      if (f.status == 404) throw _NotThere();
      // The request itself was accepted, so the password is right: a 401
      // here means this account may not see the resource (forbidden).
      final int mapped = f.status == 401 ? 403 : f.status;
      throw await _http.fail(
        'PROPFIND',
        f.status,
        mapStatus(mapped, 'PROPFIND', isRoot: path.isRoot),
      );
    }
    return ms;
  }

  List<String> _requestSegments(RelPath path) => <String>[
    ..._endpoint.requestRootSegments,
    ...path.segments,
  ];

  static bool _sameSegments(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<Never> _unreadable(String method) async => throw await _http.fail(
    method,
    207,
    const StorageOtherError(
      "The server's answer could not be read. Check the URL of the remote.",
    ),
  );

  // ---- RemoteStorage ------------------------------------------------------

  @override
  Future<List<RemoteEntry>> list(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final MultiStatus ms;
    try {
      ms = await _propfind(path, '1', collection: true, cancel: cancel);
    } on _NotThere {
      throw await _http.fail(
        'PROPFIND',
        404,
        mapStatus(404, 'PROPFIND', isRoot: path.isRoot),
      );
    }
    final List<String> self = _requestSegments(path);
    DavEntry? me;
    final List<RemoteEntry> out = <RemoteEntry>[];
    int skipped = ms.malformed;
    for (final DavEntry e in ms.entries) {
      if (_sameSegments(e.segments, self)) {
        me = e;
        continue;
      }
      if (e.segments.length != self.length + 1) continue;
      bool under = true;
      for (int i = 0; i < self.length; i++) {
        if (e.segments[i] != self[i]) {
          under = false;
          break;
        }
      }
      if (!under) continue;
      final String name = e.segments.last;
      try {
        RelPath.root.child(name);
      } on ArgumentError {
        skipped++;
        continue;
      }
      out.add(
        RemoteEntry(
          name: name,
          type: e.isDirectory ? EntryType.directory : EntryType.file,
          size: e.size,
          modified: e.modified,
        ),
      );
    }
    if (skipped > 0) {
      await _log?.add(
        LogLevel.warning,
        'webdav.list_skipped',
        'Skipped entries of a listing',
        fields: <String, String>{'count': '$skipped'},
      );
    }
    if (me == null && out.isEmpty) await _unreadable('PROPFIND');
    if (me != null && !me.isDirectory) {
      throw await _http.fail(
        'PROPFIND',
        207,
        const StorageOtherError('This is a file, not a folder.'),
      );
    }
    return out;
  }

  @override
  Future<RemoteEntry?> stat(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final MultiStatus ms;
    try {
      ms = await _propfind(path, '0', collection: path.isRoot, cancel: cancel);
    } on _NotThere {
      return null;
    }
    final List<String> self = _requestSegments(path);
    for (final DavEntry e in ms.entries) {
      if (_sameSegments(e.segments, self)) {
        return RemoteEntry(
          name: path.isRoot
              ? (_endpoint.basePath.isNotEmpty
                    ? _endpoint.basePath.last
                    : _host)
              : path.name,
          type: e.isDirectory ? EntryType.directory : EntryType.file,
          size: e.size,
          modified: e.modified,
        );
      }
    }
    return _unreadable('PROPFIND');
  }

  @override
  Future<void> createFolder(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    // `rclone serve webdav` answers 201 to a MKCOL of a folder that exists,
    // so the status alone cannot tell "made" from "was there" (design 6).
    if (await stat(path, cancel: cancel) != null) {
      throw await _http.fail(
        'MKCOL',
        null,
        mapStatus(405, 'MKCOL', isRoot: false),
      );
    }
    final DavResponse r = await _http.send(
      'MKCOL',
      _endpoint.urlFor(path.segments, collection: true),
      cancel: cancel,
    );
    if (r.status != 201) await _fail(r, 'MKCOL', isRoot: path.isRoot);
    await r.discard();
  }

  @override
  Future<void> upload(
    RelPath path,
    Stream<List<int>> data, {
    required int length,
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) async {
    cancel?.throwIfCancelled();
    final DavResponse r;
    // Until the first body byte is written the server has not touched the
    // destination, so there is nothing to clean up (WD7.5).
    bool bodyStarted = false;
    try {
      r = await _http.send(
        'PUT',
        _endpoint.urlFor(path.segments),
        headers: const <String, String>{
          'Content-Type': 'application/octet-stream',
        },
        stream: data,
        length: length,
        onSent: onProgress,
        cancel: cancel,
        onBodyStart: () => bodyStarted = true,
      );
    } on DavWriteFailed catch (w) {
      throw await _explainWriteFailure(path, w);
    } on DavBodyError catch (b) {
      if (bodyStarted) await _removeIncomplete(path);
      throw await _http.fail('PUT', null, b.error);
    } on StorageCancelled {
      if (bodyStarted) await _removeIncomplete(path);
      rethrow;
    }
    if (r.status == 500) {
      await r.discard();
      throw await _explainPut500(path, cancel);
    }
    if (r.status != 200 && r.status != 201 && r.status != 204) {
      await _fail(r, 'PUT', isRoot: false);
    }
    await r.discard();
    onProgress?.call(length);
    await _checkStoredSize(path, length, cancel);
  }

  /// Best-effort DELETE of a file that an upload left incomplete (WD7.5).
  ///
  /// Unless [knownFile], one `PROPFIND` `Depth: 0` checks the path first. A
  /// file is deleted. "Missing" is deleted too, because a server may write
  /// the partial file only after it notices the aborted upload, and a folder
  /// that was there before is never missing. A folder is left alone, because
  /// a PUT cannot have made it. When the check fails, the type is unknown
  /// and nothing is deleted: a DELETE could remove a whole folder.
  Future<void> _removeIncomplete(RelPath path, {bool knownFile = false}) async {
    if (!knownFile && !await _mayHoldPartialFile(path)) return;
    try {
      final DavResponse r = await _http.send(
        'DELETE',
        _endpoint.urlFor(path.segments),
        replyTimeout: _http.limits.cleanup,
      );
      await r.discard();
    } catch (_) {
      // The caller already has an error to report.
    }
  }

  /// True when [path] is a file or missing; false for a folder or when the
  /// check fails.
  Future<bool> _mayHoldPartialFile(RelPath path) async {
    final MultiStatus ms;
    try {
      ms = await _propfind(
        path,
        '0',
        collection: false,
        replyTimeout: _http.limits.cleanup,
      );
    } on _NotThere {
      return true;
    } catch (_) {
      return false;
    }
    final List<String> self = _requestSegments(path);
    for (final DavEntry e in ms.entries) {
      if (_sameSegments(e.segments, self)) return !e.isDirectory;
    }
    return false;
  }

  /// A write failure may hide a 401, 403 or 404 that the server sent before
  /// closing the socket (design 8.1). One small request finds out.
  Future<StorageException> _explainWriteFailure(
    RelPath path,
    DavWriteFailed w,
  ) async {
    try {
      final RelPath parent = path.parent ?? RelPath.root;
      final DavResponse r = await _http.send(
        'PROPFIND',
        _endpoint.urlFor(parent.segments, collection: true),
        headers: const <String, String>{'Depth': '0'},
        body: utf8.encode(_propfindBody),
        replyTimeout: _http.limits.cleanup,
      );
      await r.discard();
      if (r.status == 401 || r.status == 403 || r.status == 404) {
        return await _http.fail(
          'PUT',
          r.status,
          mapStatus(r.status, 'PROPFIND', isRoot: parent.isRoot),
        );
      }
    } catch (_) {
      // Keep the network error.
    }
    return _http.fail('PUT', null, w.error);
  }

  /// nginx answers 500 to a `PUT` into a missing folder, which would read
  /// as "try again" forever. One `PROPFIND` `Depth: 0` on the parent tells
  /// the two apart (spec webdav-compat, finding F1). A parent that exists, or
  /// a check that fails or runs out of time, keeps the transient error.
  ///
  /// The whole check, from connecting to the status line, is limited to
  /// [DavLimits.cleanup]; the body is never read. A cancel of [cancel] ends
  /// it at once with [StorageCancelled] (WD11.2).
  Future<StorageException> _explainPut500(
    RelPath path,
    CancelToken? cancel,
  ) async {
    final RelPath parent = path.parent ?? RelPath.root;
    final CancelToken probe = CancelToken();
    final Timer deadline = Timer(_http.limits.cleanup, probe.cancel);
    if (cancel != null) {
      unawaited(cancel.whenCancelled.then((_) => probe.cancel()));
    }
    int? status;
    try {
      final DavResponse r = await _http.send(
        'PROPFIND',
        _endpoint.urlFor(parent.segments, collection: true),
        headers: const <String, String>{
          'Depth': '0',
          'Content-Type': 'application/xml; charset=utf-8',
        },
        body: utf8.encode(_propfindBody),
        cancel: probe,
        replyTimeout: _http.limits.cleanup,
      );
      status = r.status;
      await r.drop();
    } catch (_) {
      // Out of time or failed: keep the transient error, unless the caller
      // cancelled.
    } finally {
      deadline.cancel();
    }
    if (cancel?.isCancelled ?? false) throw const StorageCancelled();
    if (status == 404) {
      return _http.fail(
        'PUT',
        500,
        parent.isRoot
            ? mapStatus(404, 'PUT', isRoot: true)
            : mapStatus(409, 'PUT', isRoot: false),
      );
    }
    return _http.fail('PUT', 500, mapStatus(500, 'PUT', isRoot: false));
  }

  Future<void> _checkStoredSize(
    RelPath path,
    int length,
    CancelToken? cancel,
  ) async {
    int? stored;
    final RemoteEntry? e = await stat(path, cancel: cancel);
    if (e == null) {
      throw await _http.fail(
        'PUT',
        null,
        const StorageOtherError(
          'The file is missing on the server after the upload.',
        ),
      );
    }
    stored = e.size;
    if (stored == null) {
      final DavResponse h = await _http.send(
        'HEAD',
        _endpoint.urlFor(path.segments),
        cancel: cancel,
      );
      await h.discard();
      if (h.status == 200) {
        final int cl = h.raw.contentLength;
        if (cl >= 0) stored = cl;
      }
    }
    if (stored == null) {
      if (!_sizeUnverifiedLogged) {
        _sizeUnverifiedLogged = true;
        await _log?.add(
          LogLevel.warning,
          'webdav.size_unverified',
          'The server does not report file sizes',
        );
      }
      return;
    }
    if (stored != length) {
      await _removeIncomplete(path, knownFile: e.type == EntryType.file);
      throw await _http.fail(
        'PUT',
        null,
        StorageOtherError(
          'The server stored $stored bytes instead of $length. '
          'Try again.',
        ),
      );
    }
  }

  @override
  Stream<List<int>> download(
    RelPath path, {
    ProgressCallback? onProgress,
    CancelToken? cancel,
  }) {
    late final StreamController<List<int>> c;
    StreamSubscription<List<int>>? sub;
    bool stopped = false;

    Future<void> run() async {
      try {
        cancel?.throwIfCancelled();
        final DavResponse r = await _http.send(
          'GET',
          _endpoint.urlFor(path.segments),
          cancel: cancel,
        );
        if (stopped) {
          await r.discard();
          return;
        }
        if (r.status != 200) await _fail(r, 'GET', isRoot: false);
        final int expected = r.raw.contentLength;
        int got = 0;
        final Completer<void> finished = Completer<void>();
        sub = r.raw
            .timeout(_http.limits.downloadStall)
            .listen(
              (List<int> chunk) {
                got += chunk.length;
                onProgress?.call(got);
                if (!c.isClosed) c.add(chunk);
              },
              onError: (Object e) async {
                if (!finished.isCompleted) finished.complete();
                if (c.isClosed) return;
                c.addError(
                  await _http.fail(
                    'GET',
                    200,
                    mapTransportError(e, host: _host),
                  ),
                );
                await c.close();
              },
              onDone: () async {
                if (!finished.isCompleted) finished.complete();
                if (c.isClosed) return;
                if (expected >= 0 && got != expected) {
                  c.addError(
                    await _http.fail(
                      'GET',
                      200,
                      const StorageNetworkError(
                        'The download stopped before the end. Try again.',
                      ),
                    ),
                  );
                }
                await c.close();
              },
              cancelOnError: true,
            );
        if (c.isPaused) sub!.pause();
        if (cancel != null) {
          unawaited(
            cancel.whenCancelled.then((_) async {
              if (c.isClosed) return;
              stopped = true;
              await sub?.cancel();
              c.addError(const StorageCancelled());
              await c.close();
            }),
          );
        }
        await finished.future;
      } on StorageException catch (e) {
        if (!c.isClosed) {
          c.addError(e);
          await c.close();
        }
      } catch (e) {
        if (!c.isClosed) {
          c.addError(mapTransportError(e, host: _host));
          await c.close();
        }
      }
    }

    c = StreamController<List<int>>(
      onListen: () => unawaited(run()),
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () async {
        stopped = true;
        await sub?.cancel();
      },
    );
    return c.stream;
  }

  @override
  Future<void> rename(RelPath from, RelPath to, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    final RemoteEntry? src = await stat(from, cancel: cancel);
    if (src == null) {
      throw await _http.fail(
        'MOVE',
        404,
        mapStatus(404, 'MOVE', isRoot: false),
      );
    }
    // Do not rely on `Overwrite: F` alone: a server that ignores it would
    // replace an existing snapshot (R4.7; spec webdav-compat, D3).
    if (await stat(to, cancel: cancel) != null) {
      throw await _http.fail(
        'MOVE',
        null,
        mapStatus(412, 'MOVE', isRoot: false),
      );
    }
    final bool dir = src.type == EntryType.directory;
    final DavResponse r = await _http.send(
      'MOVE',
      _endpoint.urlFor(from.segments, collection: dir),
      headers: <String, String>{
        'Destination': _endpoint
            .urlFor(to.segments, collection: dir)
            .toString(),
        'Overwrite': 'F',
      },
      cancel: cancel,
    );
    if (r.status != 201 && r.status != 204) {
      await _fail(r, 'MOVE', isRoot: false);
    }
    await r.discard();
  }

  @override
  Future<void> delete(RelPath path, {CancelToken? cancel}) async {
    cancel?.throwIfCancelled();
    DavResponse r = await _http.send(
      'DELETE',
      _endpoint.urlFor(path.segments),
      cancel: cancel,
    );
    if (r.status == 409) {
      // Some servers want a trailing slash on a collection (design 6).
      await r.discard();
      final RemoteEntry? e = await stat(path, cancel: cancel);
      if (e != null && e.type == EntryType.directory) {
        r = await _http.send(
          'DELETE',
          _endpoint.urlFor(path.segments, collection: true),
          cancel: cancel,
        );
      } else {
        throw await _http.fail(
          'DELETE',
          409,
          mapStatus(409, 'DELETE', isRoot: false),
        );
      }
    }
    if (r.status == 207) {
      await r.discard();
      throw await _http.fail(
        'DELETE',
        207,
        const StorageOtherError(
          'The server could not delete everything. '
          "Check the account's permissions on the server.",
        ),
      );
    }
    if (r.status != 200 && r.status != 202 && r.status != 204) {
      await _fail(r, 'DELETE', isRoot: path.isRoot);
    }
    await r.discard();
  }
}

/// A 404 on PROPFIND, for the callers that treat it as "not there".
class _NotThere implements Exception {}
