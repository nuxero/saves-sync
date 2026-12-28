/// The request pipeline of the WebDAV client (spec `webdav-remote`, design 5,
/// and `webdav-tls`, design 5).
///
/// One place that sets the authorization header, applies the time limits,
/// follows the one allowed redirect, honors cancel, applies the trust rule of
/// the remote, and turns `dart:io` failures into [StorageException]s. The password, the user name and the
/// header never leave this file.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/models/certificate.dart';
import '../domain/operation_log.dart';
import '../domain/rules/webdav_endpoint.dart';
import '../platform/secret_exception.dart';
import '../platform/storage_common.dart';
import '../platform/storage_exception.dart';
import 'webdav_errors.dart';
import 'webdav_trust.dart';

/// Time limits (design 5.3). Tests pass short values.
final class DavLimits {
  const DavLimits({
    this.connect = const Duration(seconds: 15),
    this.headers = const Duration(seconds: 60),
    this.putReply = const Duration(minutes: 10),
    this.downloadStall = const Duration(seconds: 60),
    this.cleanup = const Duration(seconds: 5),
    this.idle = const Duration(seconds: 3),
  });

  /// Opening a connection.
  final Duration connect;

  /// Receiving reply headers, for everything except PUT.
  final Duration headers;

  /// Receiving the reply to a PUT, counted from the last body byte.
  final Duration putReply;

  /// No byte received while reading a body.
  final Duration downloadStall;

  /// The cleanup requests after a failed upload.
  final Duration cleanup;

  /// An idle pooled connection.
  final Duration idle;
}

/// An upload failed while writing the body. The caller may probe the server to
/// find the real cause (design 8.1). [error] is what to throw otherwise.
final class DavWriteFailed implements Exception {
  const DavWriteFailed(this.error);
  final StorageNetworkError error;
}

/// The upload stream delivered more or fewer bytes than promised. The caller
/// removes the partial file and throws [error].
final class DavBodyError implements Exception {
  const DavBodyError(this.error);
  final StorageOtherError error;
}

/// An error that [DavHttp.fail] already logged, passed through the outer
/// `catch` of `send` so it is not logged twice.
class _Logged implements Exception {
  const _Logged(this.error);
  final StorageException error;
}

class _TooLong implements Exception {
  const _TooLong();
}

const int _discardLimit = 64 * 1024;
const Duration _discardTime = Duration(seconds: 2);

/// The reply to a request. Read the body with [readLimited], stream it
/// through [raw], or call [discard].
final class DavResponse {
  DavResponse._(this.status, this.raw, this._stall, this._cancel);

  final int status;
  final HttpClientResponse raw;
  final Duration _stall;
  final CancelToken? _cancel;

  String? header(String name) => raw.headers.value(name);

  /// Reads the whole body, failing with [StorageOtherError] above [maxBytes].
  Future<List<int>> readLimited(int maxBytes, {required String host}) async {
    final List<int> out = <int>[];
    final Completer<List<int>> done = Completer<List<int>>();
    late StreamSubscription<List<int>> sub;
    void fail(Object e) {
      if (!done.isCompleted) done.completeError(e);
      sub.cancel();
    }

    sub = raw
        .timeout(_stall)
        .listen(
          (List<int> c) {
            out.addAll(c);
            if (out.length > maxBytes) {
              fail(
                const StorageOtherError(
                  'The server sent an answer that is too long to read.',
                ),
              );
            }
          },
          onError: (Object e) => fail(mapTransportError(e, host: host)),
          onDone: () {
            if (!done.isCompleted) done.complete(out);
          },
          cancelOnError: true,
        );
    final CancelToken? c = _cancel;
    if (c != null) {
      unawaited(c.whenCancelled.then((_) => fail(const StorageCancelled())));
    }
    return done.future;
  }

  /// Closes the connection without reading the body.
  Future<void> drop() => raw.listen(null).cancel();

  /// Releases the connection. Reads a small body to keep it reusable, and
  /// drops the connection when the body is long, takes more than
  /// [_discardTime] in total, or the request's cancel token fires. A body
  /// that trickles in therefore cannot hold the caller (webdav-compat
  /// review: a redirect body read inside a time-limited check).
  Future<void> discard() async {
    final Completer<void> done = Completer<void>();
    int n = 0;
    late StreamSubscription<List<int>> sub;
    void stop() {
      if (done.isCompleted) return;
      sub.cancel();
      done.complete();
    }

    final Timer limit = Timer(_discardTime, stop);
    final CancelToken? token = _cancel;
    if (token != null) {
      unawaited(token.whenCancelled.then((_) => stop()));
    }
    sub = raw
        .timeout(_discardTime)
        .listen(
          (List<int> c) {
            n += c.length;
            if (n > _discardLimit) stop();
          },
          onError: (Object _) {
            if (!done.isCompleted) done.complete();
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
          cancelOnError: true,
        );
    await done.future;
    limit.cancel();
  }
}

typedef PasswordReader = Future<String?> Function();

final class DavHttp {
  DavHttp({
    required this.endpoint,
    required this.username,
    required this.readPassword,
    HttpClient Function()? clientFactory,
    this.limits = const DavLimits(),
    this.log,
    this.trust = const DavTrust.system(),
  }) {
    if (username.contains(':')) {
      throw const StorageOtherError(
        'The user name must not contain ":". Check the user name of the '
        'remote.',
      );
    }
    final HttpClient c = createDavClient(
      trust: trust,
      clientFactory: clientFactory,
      onRejected: (CertificateInfo info) => _rejected = info,
    );
    c
      ..autoUncompress = false
      ..idleTimeout = limits.idle
      ..connectionTimeout = limits.connect
      ..maxConnectionsPerHost = 4
      ..userAgent = 'SaveSync';
    _client = c;
  }

  final WebDavEndpoint endpoint;
  final String username;
  final DavLimits limits;
  final OperationLog? log;
  final PasswordReader readPassword;

  /// The trust rule of the remote (spec `webdav-tls`). Applied by the one
  /// client below, so every request and every new connection follows it.
  final DavTrust trust;
  late final HttpClient _client;
  Future<String>? _password;

  /// The last certificate the callback refused. One slot per client, because
  /// the callback does not know the request (design 5.4, risk 3). It is never
  /// cleared: a certificate failure always follows a callback that wrote it,
  /// so with overlapping handshakes every failed call still gets details.
  CertificateInfo? _rejected;

  String get host => endpoint.root.host;

  void close() => _client.close(force: true);

  Future<String> _getPassword() => _password ??= _loadPassword();

  /// Only a password that was read is cached. Any failure clears the cache,
  /// so the next call reads again, for example after the keyring is unlocked.
  Future<String> _loadPassword() async {
    try {
      final String? p = await readPassword();
      if (p == null) {
        throw const StorageAuthFailed(
          'No password is saved for this remote. '
          'Open the remote and enter it again.',
          reason: AuthFailedReason.passwordUnavailable,
        );
      }
      return p;
    } on SecretStoreException catch (e) {
      _password = null;
      throw StorageAuthFailed(
        e.message,
        reason: AuthFailedReason.passwordUnavailable,
        cause: e,
      );
    } catch (_) {
      _password = null;
      rethrow;
    }
  }

  /// Logs a failed call and returns [e] for the caller to throw (WD13).
  /// Cancels are not failures.
  Future<StorageException> fail(
    String method,
    int? status,
    StorageException e,
  ) async {
    if (e is! StorageCancelled) {
      await log?.add(
        LogLevel.warning,
        'webdav.request',
        'WebDAV request failed',
        fields: <String, String>{
          'method': method,
          'status': status?.toString() ?? 'none',
          'error': e.runtimeType.toString(),
          if (e is StorageTrustRequired) 'trust': e.problem.name,
        },
      );
    }
    return e;
  }

  Future<T> _race<T>(
    Future<T> f,
    CancelToken? cancel, {
    void Function(T late)? onLate,
  }) {
    if (cancel == null) return f;
    final Completer<T> c = Completer<T>();
    f.then(
      (T v) {
        if (c.isCompleted) {
          onLate?.call(v);
        } else {
          c.complete(v);
        }
      },
      onError: (Object e, StackTrace st) {
        if (!c.isCompleted) c.completeError(e, st);
      },
    );
    cancel.whenCancelled.then((_) {
      if (!c.isCompleted) c.completeError(const StorageCancelled());
    });
    return c.future;
  }

  static const Set<String> _slashRedirectMethods = <String>{
    'PROPFIND',
    'MKCOL',
    'DELETE',
    'GET',
  };

  /// Sends one request and returns the reply, whatever its status.
  ///
  /// Throws [StorageException] for failures to talk to the server, and
  /// [DavWriteFailed] when the body of an upload could not be written. A 401
  /// clears the cached password. [stream] and [length] send a body of exactly
  /// [length] bytes without chunked encoding; [body] sends a small body from
  /// memory. [onBodyStart] runs once, just before the first body byte of
  /// [stream] is written: from then on the server may hold part of the file.
  Future<DavResponse> send(
    String method,
    Uri url, {
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
    Stream<List<int>>? stream,
    int? length,
    CancelToken? cancel,
    void Function(int sent)? onSent,
    Duration? replyTimeout,
    bool followSlashRedirect = true,
    void Function()? onBodyStart,
  }) async {
    cancel?.throwIfCancelled();
    // Before the password is read and before any connection: an http://
    // request needs the user's confirmation (R2.6, design 5.3).
    if (url.scheme != 'https' && !_plainHttpAllowedFor(url)) {
      throw await fail(method, null, plainHttpNotConfirmed);
    }
    final String pw = await _getPassword();
    final String auth = 'Basic ${base64.encode(utf8.encode('$username:$pw'))}';
    final bool isPut = stream != null;
    try {
      final HttpClientRequest r = await _race<HttpClientRequest>(
        _client
            .openUrl(method, url)
            .timeout(
              limits.connect,
              onTimeout: () => throw TimeoutException('connect'),
            ),
        cancel,
        onLate: (HttpClientRequest late) => late.abort(),
      );
      if (cancel?.isCancelled ?? false) {
        r.abort();
        throw const StorageCancelled();
      }
      r.followRedirects = false;
      headers.forEach(r.headers.set);
      r.headers.set(HttpHeaders.authorizationHeader, auth);
      r.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      r.contentLength = stream != null ? length! : (body?.length ?? 0);
      StreamSubscription<void>? cancelWatch;
      if (cancel != null) {
        cancelWatch = cancel.whenCancelled.asStream().listen(
          (_) => r.abort(const StorageCancelled()),
        );
      }
      try {
        if (body != null && body.isNotEmpty) r.add(body);
        if (stream != null) {
          int sent = 0;
          final Stream<List<int>> counted = stream.map((List<int> c) {
            if (sent + c.length > length!) throw const _TooLong();
            sent += c.length;
            onSent?.call(sent);
            return c;
          });
          onBodyStart?.call();
          try {
            await r.addStream(counted);
          } on _TooLong {
            r.abort();
            throw const DavBodyError(
              StorageOtherError(
                'The data for the upload is longer than expected.',
              ),
            );
          } catch (e) {
            r.abort();
            if (cancel?.isCancelled ?? false) throw const StorageCancelled();
            if (e is StorageException || e is DavBodyError) rethrow;
            throw DavWriteFailed(
              mapTransportError(e, host: host) is StorageNetworkError
                  ? mapTransportError(e, host: host) as StorageNetworkError
                  : const StorageNetworkError(
                      'The connection to the server broke. Try again.',
                    ),
            );
          }
          // abort() makes addStream finish quietly (spike d2).
          if (cancel?.isCancelled ?? false) throw const StorageCancelled();
          if (sent != length) {
            r.abort();
            throw const DavBodyError(
              StorageOtherError(
                'The data for the upload is shorter than expected.',
              ),
            );
          }
        }
        final Duration wait =
            replyTimeout ?? (isPut ? limits.putReply : limits.headers);
        final HttpClientResponse resp = await r.close().timeout(
          wait,
          onTimeout: () {
            r.abort();
            throw TimeoutException('no reply');
          },
        );
        cancel?.throwIfCancelled();
        if (resp.statusCode == 401) _password = null;
        final DavResponse out = DavResponse._(
          resp.statusCode,
          resp,
          limits.downloadStall,
          cancel,
        );
        if (followSlashRedirect &&
            !isPut &&
            _slashRedirectMethods.contains(method) &&
            const <int>{301, 302, 307, 308}.contains(resp.statusCode) &&
            _isSlashRedirect(resp, url)) {
          await out.discard();
          return await send(
            method,
            url.replace(path: '${url.path}/'),
            headers: headers,
            body: body,
            cancel: cancel,
            followSlashRedirect: false,
          );
        }
        if (url.scheme == 'http' &&
            const <int>{301, 302, 307, 308}.contains(resp.statusCode) &&
            _isHttpsUpgrade(resp, url)) {
          await out.discard();
          throw _Logged(
            await fail(
              method,
              resp.statusCode,
              const StorageOtherError(httpsOnlyMessage),
            ),
          );
        }
        return out;
      } finally {
        await cancelWatch?.cancel();
      }
    } catch (e) {
      if (e is DavWriteFailed || e is DavBodyError) rethrow;
      if (cancel?.isCancelled ?? false) throw const StorageCancelled();
      if (e is _Logged) throw e.error;
      final CertificateInfo? rejected = _rejected;
      if (rejected != null && isCertificateVerifyFailure(e)) {
        final DavTrust t = trust;
        throw await fail(
          method,
          null,
          certificateRejected(rejected, t is PinnedTrust ? t.pin : null),
        );
      }
      final StorageException mapped = mapTransportError(e, host: host);
      throw await fail(method, null, mapped);
    }
  }

  /// An `http://` request needs a [PlainHttpTrust] for its own origin, so a
  /// confirmation never covers another server (WT2.4).
  bool _plainHttpAllowedFor(Uri url) {
    final DavTrust t = trust;
    return t is PlainHttpTrust && webDavOrigin(url.toString()) == t.origin;
  }

  /// `Location` is the same host and path on `https://` (WT2.6). The request
  /// is not repeated: switching the scheme silently would hide that the
  /// password already went over `http://`.
  bool _isHttpsUpgrade(HttpClientResponse resp, Uri url) {
    final String? loc = resp.headers.value(HttpHeaders.locationHeader);
    if (loc == null) return false;
    final Uri? target = Uri.tryParse(loc);
    if (target == null) return false;
    final Uri abs = url.resolveUri(target);
    return abs.scheme == 'https' &&
        abs.host == url.host &&
        (abs.path == url.path || abs.path == '${url.path}/');
  }

  bool _isSlashRedirect(HttpClientResponse resp, Uri url) {
    final String? loc = resp.headers.value(HttpHeaders.locationHeader);
    if (loc == null) return false;
    final Uri? target = Uri.tryParse(loc);
    if (target == null) return false;
    final Uri abs = url.resolveUri(target);
    if (abs.scheme != url.scheme ||
        abs.host != url.host ||
        abs.port != url.port ||
        abs.hasQuery ||
        !abs.path.endsWith('/') ||
        url.path.endsWith('/')) {
      return false;
    }
    // Compared by decoded segments, not as strings: Apache writes the
    // `Location` with lower-case hex and `(` `)` unencoded, while the client
    // encodes them (spec webdav-compat, D4).
    final List<String>? want = decodeHref(url.path);
    final List<String>? got = decodeHref(abs.path);
    if (want == null || got == null) return false;
    if (got.length != want.length) return false;
    for (int i = 0; i < want.length; i++) {
      if (got[i] != want[i]) return false;
    }
    return true;
  }
}
