# Design: webdav-remote

Section numbers here are referred to by `tasks.md`. Requirement IDs (WD1 to WD15) refer to `requirements.md`.

## 1. Project layout

```
lib/
  domain/rules/
    webdav_endpoint.dart                 # NEW: parseWebDavEndpoint, WebDavEndpoint, segment encoding (section 4)
  platform/
    storage_exception.dart               # + AuthFailedReason, StorageAuthFailed.reason (section 2)
  adapters/
    webdav_services.dart                 # NEW: createWebDavStorage(remote, secrets, log)
    webdav_storage.dart                  # NEW: WebDavStorage implements RemoteStorage (section 6)
    webdav_http.dart                     # NEW: one request pipeline: auth, limits, redirect, cancel, abort (section 5)
    webdav_xml.dart                      # NEW: Multi-Status parser (section 6.1)
    webdav_errors.dart                   # NEW: status and exception to StorageException (section 7)
test/
  fakes/fake_webdav_server.dart          # NEW: in-process HTTPS WebDAV server with fault switches (section 10.1)
  fakes/remote_storage_contract.dart     # make() may now be async
  fixtures/webdav/ca.pem, server.pem, server.key   # NEW: test authority, see 10.1
  adapters/webdav_*_test.dart            # NEW: one file per class above, plus the contract run
  adapters/webdav_rclone_test.dart       # NEW: runs only when WEBDAV_TEST_URL is set (CI job)
  adapters/webdav_large_test.dart        # NEW: tag `large`, memory test (section 8.2)
tool/make_webdav_test_certs.py           # NEW: regenerates the fixtures
docs/webdav.md
docs/manual-tests/webdav-remote.md
```

No new layer. `adapters` may import `dart:io`, `domain` and `platform`. The endpoint rules live in `domain` because they are pure and `remotes-ui` will call them to validate the form. For that reason `urlFor` takes a `List<String>` of segments (`RelPath.segments`), since `domain` cannot import `RelPath` from `platform`.

New dependency: `xml` (section 3.2). No other.

## 2. Interface change

```dart
// lib/platform/storage_exception.dart
enum AuthFailedReason {
  credentials,          // HTTP 401: user name or password wrong
  forbidden,            // HTTP 403: the account may not do this
  passwordUnavailable,  // no saved password, or the SecretStore could not give it
}
final class StorageAuthFailed extends StorageException {
  final AuthFailedReason reason;
  const StorageAuthFailed(super.message, {this.reason = AuthFailedReason.credentials, super.cause});
}
```

This follows `AccessLostReason` from `folder-access`: an optional field with a default, so existing code keeps compiling. The UI needs it because the three cases need three different actions (edit the password, ask the server admin, open the remote and enter the password). The doc comment on the class changes from "HTTP 401 or 403" to list the three reasons.

The test contract changes in one way: `remoteStorageContract(FutureOr<RemoteStorage> Function() make)`, with `setUp(() async => s = await make())`. A WebDAV test has to create its own base folder on the server before the first test call. The two existing callers pass a sync function and keep working.

## 3. Choices

### 3.1 Decision D1: `dart:io` `HttpClient`, not a package

| Option | Streaming upload | Streaming download | Preemptive Basic | Certificate control for `webdav-tls` | Cost |
|---|---|---|---|---|---|
| `webdav_client` 1.2.x (on `dio`) | No. `write` takes a `Uint8List`. `writeFromFile` takes a path, so it cannot read a Storage Access Framework document. | Only to a file path (`read2File`), not to a stream | Its own digest/basic handling | Through `dio` adapters | Last release May 2024. Two extra layers. Reads whole directories as objects. |
| `webdav_client_plus` | Same limits as above, as far as its README states | Same | Same | Same | Newer, one maintainer, same shape |
| `package:http` with `StreamedRequest` | Yes, but `IOClient` hides the `HttpClient`, so there is no way to set timeouts, abort or the trust context | Yes | Yes (own header) | Only by passing an `HttpClient` to `IOClient` | One more layer over `dart:io` for no gain |
| **`dart:io` `HttpClient`** | **Yes: `contentLength` set, `addStream` waits for each chunk (back-pressure)** | **Yes: the response is a stream** | **Yes: set the header ourselves** | **`SecurityContext` and `badCertificateCallback` on the same object** | **We write the 6 methods and the XML parsing ourselves (about 600 lines)** |

Why `dart:io`:
- Neither WebDAV package can stream a file from a `Stream<List<int>>`, which is what `RemoteStorage.upload` gives us. Files come from SAF documents on Android, so a path is not available. R10.1 (4 GB) rules them out.
- `webdav-tls` needs a per-remote trusted certificate. `HttpClient` takes a `SecurityContext` directly. With a wrapper package that work would depend on the wrapper's internals.
- Android and Linux both have `dart:io`, and the app has no web target.
- The cost is the parsing and the error mapping. Those are the parts that need tests whatever the client is, because servers differ (section 6.1).

`dart:io` limits that matter here: HTTP/1.1 only, no `Expect: 100-continue`, and no per-request timeouts (we add them, section 5.3).

### 3.2 Decision D2: `xml` package for Multi-Status

PROPFIND answers are namespace-prefixed XML that differs by server (`D:`, `d:`, default namespace, `lp1:`). A regex cannot do it safely, and writing an XML parser is not worth it. `xml` (pure Dart, `^7.x`; the SDK constraint of this repository is `^3.14.4`, which it needs) is the standard package, with no native code. The parse uses the DOM API on a string that is capped at 64 MiB (WD5.8); 10,000 entries are about 5 MB, which is fine. A streaming parse is left out because of the cap and because lists are read one folder at a time.

External entities are not an issue: `xml` does not resolve external entities or fetch DTDs. A test with a `<!DOCTYPE ... SYSTEM "file:///etc/passwd">` answer pins this.

## 4. URLs, base path and names (`domain/rules/webdav_endpoint.dart`)

```dart
final class WebDavEndpoint {
  final Uri root;                 // https URL, path ends with '/', percent-encoding as typed (WD3.3)
  final List<String> basePath;    // decoded segments (WD3.4)
  Uri urlFor(List<String> segments, {bool collection = false});   // root + base + encoded segments
  List<String> get requestRootSegments;                  // decoded segments of root.path + basePath (for href matching, 5.3)
}
sealed class EndpointResult {}
final class EndpointValid extends EndpointResult { final WebDavEndpoint endpoint; }
final class EndpointInvalid extends EndpointResult { final String message; }   // plain language
EndpointResult parseWebDavEndpoint(String url, String? basePath);
```

| Input | Result |
|---|---|
| `https://dav.example.com` | valid, path `/` |
| `https://dav.example.com/remote.php/dav/files/me` | valid, path `/remote.php/dav/files/me/` |
| `https://dav.example.com:8443/x/` | valid |
| `http://…` | invalid: "Use an address that starts with https://." (changed by `webdav-tls`) |
| `https://me:pw@host/` | invalid: "Do not put the user name or password in the address. Use the fields below." |
| `https://host/?a=1`, `https://host/#x` | invalid: query and fragment are not allowed |
| `dav.example.com` (no scheme) | invalid: "The address must start with https://." The UI does not guess. |
| basePath `Saves/My Games`, `/Saves//Games/` | segments `Saves`, `My Games` / `Saves`, `Games` |
| basePath `a/../b`, `./x` | invalid |

**Encoding** (`encodeSegment`): UTF-8 bytes; keep `A-Z a-z 0-9 - . _ ~`; everything else is `%XX` with upper-case hex. `Uri.encodeComponent` is not used because it keeps `! ' ( ) *`, which some servers and proxies treat differently, and a hand-written 10-line function is easier to pin with a table test than a library's rules. `urlFor` builds the URL as a string and calls `Uri.parse`, so Dart does not re-encode it. A unit test round-trips a table of names through `urlFor` and `Uri.pathSegments` (which decodes) to prove the string is what a server sees.

Lone surrogates in a name (possible in Dart strings, not in valid text) are encoded as U+FFFD by `utf8.encode`. `RelPath` already rejects NUL and slashes. Names are otherwise not touched (WD3.6).

**Decoding** (`decodeHref`): take the path of the `href` (if it is an absolute URL, take its path and ignore scheme and host: some servers answer with their internal address behind a reverse proxy), split on `/`, `Uri.decodeComponent` each segment as UTF-8. A malformed sequence (`%zz`, or bytes that are not UTF-8) skips that entry (counted, WD5.4). `+` is not turned into a space: in a path it is a plus.

## 5. Request pipeline (`webdav_http.dart`)

One class, `DavHttp`, used by every operation:

```dart
final class DavHttp {
  DavHttp(this.endpoint, this.username, this._password /* Future<String> Function() */, {HttpClient Function()? clientFactory, DavLimits limits, OperationLog log});
  Future<DavResponse> send(String method, Uri url, {Map<String,String> headers, List<int>? body, Stream<List<int>>? stream, int? length, CancelToken? cancel, DavLimits? limits});
  void close();
}
```

### 5.1 Client setup

One `HttpClient` per `WebDavStorage`, from `clientFactory` or the default. Settings: `autoUncompress = false`, `idleTimeout = 3 s`, `connectionTimeout = 15 s`, `maxConnectionsPerHost = 4`, `userAgent = 'SaveSync'`. The idle timeout is shorter than Apache's default `KeepAliveTimeout` (5 s), so the client drops a pooled connection before the server does and a first request after a pause does not hit a half-closed socket. A request that still hits one fails with a `HttpException` ("Connection closed before full header was received"), which is transient (WD10.3); the retry in `snapshot-listing` repeats it on a new connection.

`findProxy` stays at the default (the environment variables on Linux, the system setting on Android). `close()` calls `HttpClient.close()`; `RemoteStorage` has no close method, so a caller that forgets lets the idle sockets expire after 3 seconds, which is harmless.

### 5.2 One request

1. `cancel?.throwIfCancelled()` (WD11.3).
2. Read the password (cached, WD4.2). On `null` or `SecretStoreException`: throw `StorageAuthFailed(passwordUnavailable)`. No request has been sent.
3. `openUrl(method, url)`; headers: `Authorization`, `Accept-Encoding: identity`, `Content-Type: application/xml; charset=utf-8` for PROPFIND, `Depth`, `Overwrite`, `Destination`, as the operation needs. `contentLength` is set explicitly for every request that has a body, and is 0 for `MKCOL`, `MOVE` and `DELETE`, so no request is chunked.
4. Send the body (section 8.1) and receive the headers within the limit of the operation.
5. A 301, 302, 307 or 308 goes to the redirect rule (5.4); a 401 clears the cached password; the reply goes back as `DavResponse(status, headers, bodyStream)`.
6. The caller either reads the body with `readLimited(maxBytes)` or calls `discard()`, which reads at most 64 KiB and otherwise cancels the subscription, closing that connection so a large body of an error page is not downloaded.

The user name and password are only ever in the `Authorization` header string, which is built in this class and handed to `request.headers.set`. The class has no `toString`, no log call touches the headers, and exceptions from `dart:io` are mapped (section 7) and not passed on as `message`. `cause` holds the original `dart:io` exception, whose text can contain the host and port (`SocketException: ... address = dav.example.com`) but not the headers. Nothing logs `cause` (the contract of `StorageException`).

### 5.3 Limits

```dart
final class DavLimits {
  final Duration connect;          // 15 s
  final Duration headers;          // 60 s, for everything except PUT
  final Duration putReply;         // 10 min, counted from the last body byte
  final Duration downloadStall;    // 60 s without a received byte
  final Duration cleanup;          // 5 s, the DELETE after a failed PUT
}
```

`dart:io` has only a connection timeout, so the others are `Future.timeout` around `request.close()` (the reply) and `Stream.timeout` on the response body, each of which aborts the request when it fires. `putReply` is long because a server may spend minutes after the last byte of a 4 GB upload before it answers (Nextcloud assembles and moves the file first). The value is a guess to be checked in `webdav-compat` (section 11, point 4). Tests inject millisecond values.

`connect` limits the whole `openUrl` (TCP connect and TLS handshake), not only the TCP connect that `HttpClient.connectionTimeout` covers. A test found that a server that accepts the TCP connection and never answers the handshake otherwise hangs without limit.

### 5.4 Redirects and cancel

Redirect rule (WD9): only for `PROPFIND`, `MKCOL`, `DELETE` and `GET`; only when `Location`, resolved against the request URL, equals the request URL with one `/` appended and has the same scheme, host and port; once per call. Everything else throws `StorageOtherError("The server moved this address. Check the URL of the remote.")`. `PUT` and `MOVE` are never repeated, because `PUT` has a consumed stream and `MOVE`'s `Destination` would be out of date.

Cancel: the pipeline listens to `cancel.whenCancelled`. In any state it calls `request.abort(StorageCancelled())` (before the reply), or cancels the response subscription (during the body), then completes the call with `StorageCancelled`. `HttpClientRequest.abort` closes the socket, so a cancel during an upload also ends the transfer on the wire. A cancel that arrives while waiting for a connection is handled by awaiting `openUrl` in a race with `whenCancelled`. The call throws `StorageCancelled` at once, and the request that opens later is aborted. `HttpClient.close(force: true)` is not used for this: it cancels every request of the client (spike d1), which is right only for `close()`.

## 6. Operations (`webdav_storage.dart`)

URLs come from `endpoint.urlFor(path, collection: …)`; a collection URL ends with `/`.

| Method | Request | Success | Notes |
|---|---|---|---|
| `list(path)` | `PROPFIND` `Depth: 1`, body in 6.1, URL with `/` | 207 | A 404 on `RelPath.root` is "base path not found" (WD10.6). The listing of a file (not a folder) returns one entry with the file's own segments, which is not the folder: it is the "neither itself nor children" case, so `StorageOtherError`. |
| `stat(path)` | `PROPFIND` `Depth: 0`, URL without `/` | 207 | 404 gives `null`. A 301 that adds a `/` is followed once (WD9.2). The entry's name is the last segment of `path` (for the root, see below). |
| `createFolder(path)` | `PROPFIND` `Depth: 0`, then `MKCOL`, URL with `/` | 201 | 405 exists, 409 parent missing. The `PROPFIND` first is needed because `rclone serve webdav` answers 201 to a `MKCOL` of a folder that exists, which would break the "throws `StorageAlreadyExists`" rule of the interface (found by the rclone run, decision D9). A folder created by someone else between the two requests is not detected. |
| `upload(...)` | `PUT` | 200, 201, 204, then the size check (6.2) | Section 8.1. |
| `download(...)` | `GET` | 200 | Section 8.3. 206 and `Range` are never used. |
| `rename(from, to)` | `PROPFIND` `Depth: 0` on `from`, then `MOVE` `Overwrite: F`, `Destination: <absolute URL>` | 201, 204 | Collections use a `/` in both URLs. A 404 from the PROPFIND throws `StorageNotFound` without a `MOVE`. |
| `delete(path)` | `DELETE`, URL without `/` | 200, 202, 204 | 207 is a failure. On 409 or a 301-with-slash (what nginx's DAV module is known to answer for a collection without `/`, to be confirmed in `webdav-compat`), `stat` the path and, if it is a collection, send the `DELETE` once with the `/`. |

`stat(RelPath.root)` is valid (the base path folder): the entry's `name` is the last segment of the base path, or the host name when there is none. Callers use it only for existence. A test pins this.

### 6.1 PROPFIND body and parsing

```xml
<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:"><d:prop>
  <d:resourcetype/><d:getcontentlength/><d:getlastmodified/>
</d:prop></d:propfind>
```

Asking for named properties only keeps answers small and avoids `allprop`, which some servers (Nextcloud) answer with many extra properties per entry.

Parser, per `response` element (matched by local name and namespace `DAV:`, not by prefix):

1. `href`: text of the first `href`, trimmed, decoded (section 4). An empty `href` skips the entry.
2. Properties: walk every `propstat`; take a property from a `propstat` whose `status` line holds `200` (or from one with no status). A property that only appears under `404` is absent.
3. `resourcetype` holds a `collection` child: directory. Else file.
4. `getcontentlength`: `int.tryParse(text.trim())`, kept when `>= 0` and the entry is a file.
5. `getlastmodified`: `HttpDate.parse`, in a try; null on failure. Some servers answer ISO 8601; that is also tried with `DateTime.tryParse`.
6. Self or child (WD5.3): compare the decoded segments with `endpoint.requestRootSegments + path.segments`. Equal (ignoring a trailing empty segment) is the folder itself. One more segment is a child. Others are skipped.

If a reverse proxy rewrites the path so that no `href` starts with the request path, every entry is skipped and `list` throws (WD5.5). This is deliberate: an error the user can report beats an empty list that `pull` reads as "no snapshots". `webdav-compat` can add a rule per server product if it is found in practice.

The 64 MiB cap (WD5.8) is enforced by `readLimited` while the bytes arrive, so an endless answer does not fill memory.

### 6.2 Upload size check

After the `PUT` succeeds: `PROPFIND` `Depth: 0` and compare `getcontentlength` with `length` (R4.4). If the property is missing, send `HEAD` and use `Content-Length`. If neither works, the upload counts as done and the first time per object it logs `webdav.size_unverified` (decision D5). A wrong size deletes the file (best effort) and throws `StorageOtherError`.

Cost: one extra request per file. For a 10,000-file snapshot that is 10,000 small requests on a kept-alive connection, which is on the order of a few minutes on a slow link. R4.4 asks for the check, and `StorageFolderRemote` checks too; `push` does not need to call `stat` a second time, and the doc comment on `upload` in `remote_storage.dart` is updated to say that an implementation verifies the size where the server allows it.

## 7. Errors (`webdav_errors.dart`)

### 7.1 Mapping

First match wins. "Op" means the rule applies only to that method.

| Condition | Exception | Message (fixed text) |
|---|---|---|
| Password missing or `SecretStoreException` | `StorageAuthFailed(passwordUnavailable)` | "No password is saved for this remote. Open the remote and enter it again." |
| 401 | `StorageAuthFailed(credentials)` | "The server did not accept the user name or password. Check them in the remote's settings." |
| 403 | `StorageAuthFailed(forbidden)` | "This account is not allowed to do that on the server. Check its permissions and the base path." |
| 404, path is `root` | `StorageNotFound` | "The base path was not found on the server. Check the base path of the remote." |
| 404 | `StorageNotFound` | "Not found on the server." |
| 405, `MKCOL` | `StorageAlreadyExists` | "A folder with this name already exists." |
| 405, other methods | `StorageOtherError` | "The server does not support WebDAV at this address. Check the URL of the remote." |
| 409, `MKCOL`, `PUT`, `MOVE` | `StorageNotFound` | "The folder to put this in does not exist on the server." |
| 412, `MOVE` | `StorageAlreadyExists` | "Something with this name already exists." |
| 413, 507 | `StorageOtherError` | "The server has no space left, or the file is too big for it. Free space on the server, or ask its owner to raise the upload limit." |
| 423 | `StorageOtherError` | "The file is locked on the server. Try again later." |
| 301, 302, 307, 308 (not the slash rule) | `StorageOtherError` | "The server moved this address. Check the URL of the remote." |
| 501 | `StorageOtherError` | "The server does not support WebDAV at this address. Check the URL of the remote." |
| 408, 425, 429, 500, 502, 503, 504 | `StorageNetworkError` | "The server is busy or had a problem. Try again in a moment." |
| any other 4xx or 5xx | `StorageOtherError` | "The server refused the request (HTTP <code>)." |
| 2xx that the operation does not expect (for example 200 to `PROPFIND`) | `StorageOtherError` | "The address does not look like a WebDAV server. Check the URL of the remote." |
| `CertificateException`, or `HandshakeException` whose OS error mentions a certificate | `StorageOtherError` | "The server's certificate is not trusted, has expired or does not match the address. Check the URL of the remote." |
| `SocketException` (refused, unreachable, DNS, reset, broken pipe) | `StorageNetworkError` | "Could not reach the server <host>. Check your Wi-Fi and the address." |
| `HandshakeException` (other), `HttpException`, `TlsException` | `StorageNetworkError` | "The connection to the server broke. Try again." |
| `TimeoutException` | `StorageNetworkError` | "The server did not answer in time. Check your connection and try again." |
| `StorageCancelled` | rethrown as is | |
| anything else | `StorageOtherError` | "The server gave an unexpected answer." |

`<host>` is the only place a name from the configuration enters a message (WD10.1). It is read from the endpoint, not from the exception text.

500 is on the transient list although some servers use it for permanent errors. Retrying costs three attempts of at most a few seconds in `snapshot-listing`, and Nextcloud answers a locked database with 500. Not retrying a push of 3 GB for one hiccup costs more. If a server is found that returns a permanent 500, `webdav-compat` can narrow this.

### 7.2 Repeating an operation

`snapshot-listing` repeats operations that fail with `StorageNetworkError`. That is safe for `list`, `stat`, `download` and `upload` (a `PUT` replaces the file). It is not automatically safe for the other three, and `push` must know:

| Operation | If the first try reached the server but the reply was lost, the repeat gives |
|---|---|
| `createFolder` | `StorageAlreadyExists` |
| `rename` | `StorageNotFound` (source gone) |
| `delete` | `StorageNotFound` |

This spec does not hide it, because a wrapper that guesses ("it exists, so my first try worked") is wrong when someone else made the folder. `snapshot-listing` and `push` handle it with a `stat`. The same remark goes into `docs/webdav.md`.

## 8. Streaming

### 8.1 Upload

```
final req = await client.openUrl('PUT', url);
req.contentLength = length;                      // never chunked
req.headers.set(...);                            // Authorization etc.
int sent = 0;
final counted = data.map((chunk) {
  if (sent + chunk.length > length) throw _TooLong();
  sent += chunk.length; return chunk;
});
unawaited(req.addStream(counted)...);            // back-pressure: addStream waits for each chunk to be written
final reply = await req.close().timeout(putReply)
```

`HttpClientRequest.addStream` pulls the next chunk only after the previous one is written to the socket, so memory holds one chunk of the caller's stream plus the socket buffer. `map` is used, not an `async*` wrapper, for the reason `StorageFolderRemote` documents: a cancel must reach the source stream.

A server may answer before it has read the body (403, 409, 413 and 507 come early). **The spike (section 11, point 1) showed that `dart:io` cannot show that reply during the upload**:

- When the server keeps reading, `request.done` completes only after the whole body is written (a 100 MiB `PUT` at 50 ms per MiB: `addStream` finished at 5152 ms, `done` fired with the 507 at 5159 ms). The correct status arrives, but only after all the bytes were sent.
- When the server replies and then closes the socket (what many servers do for 413 and 507), `addStream` fails with a `SocketException` (`Broken pipe` or `Connection reset by peer`) and `request.close()` and `request.done` then **never complete** (the spike's 5 second timeout fired). The early status is lost.

So the pipeline does this:

1. After any write error, it calls `request.abort()` and does not await `close()` or `done` without a timeout. An un-timed `await close()` would hang.
2. A write error maps to `StorageNetworkError` ("The connection to the server broke. Try again."), even when the real cause was a 507 or 413. This is the documented limit of WD7.7: the no-space message appears when the server reads the whole body first, and not when it closes the socket early.
3. After a write error, the engine's retry runs the same `PUT` again, which gives the same error. To help the user find the cause, `upload` runs one `PROPFIND` `Depth: 0` on the parent folder after a write error, with the 5 second `cleanup` limit. A 401, 403 or 404 from it replaces the network error with the matching authentication or not-found error. A 207 keeps the network error. A quota check with `quota-available-bytes` (RFC 4331) before a push would find a full server early; it is left to a later spec (section 11, point 1).

Short stream (fewer bytes than `length`): `addStream` completes, `close()` throws `HttpException: Content size below specified contentLength`. The pipeline catches it, aborts, and maps it to `StorageOtherError("The data for the upload is shorter than expected.")` (the same fixed text that `StorageFolderRemote` uses in spirit). `_TooLong` maps the same way. Both go on to the cleanup of WD7.5. `send` reports through `onBodyStart` when the first body byte is about to be written, and `upload` cleans up only after that, so a cancel while connecting sends nothing. The cleanup runs one `PROPFIND` `Depth: 0` and skips the `DELETE` when the path is a folder, which a `PUT` cannot have made. A missing path still gets the `DELETE`, because a server may write the partial file only after it notices the abort, and an existing folder is never missing. A failed `PROPFIND` skips the `DELETE`: leaving a partial file is the smaller risk than removing a folder.

Progress: `onProgress(sent)` is called from `map` after each chunk, which is when the chunk was handed to the socket. After a 2xx the final `onProgress(length)` is sent, then the size check runs.

### 8.2 Memory and 4 GB

- Content length is a Dart `int`: 64-bit on both targets, so 4 GB + 1 works.
- Nothing in `lib/adapters/webdav_*.dart` reads a body into memory except `readLimited` (PROPFIND, capped), and a test scans the files for `consolidateHttpClientResponseBytes`, `readAsBytes`, `toBytes` and `BytesBuilder` outside `readLimited` (as `local_folder_access_test.dart` does).
- Test `webdav_large_test.dart` (tag `large`, run by the `webdav-rclone` job, not by `flutter test`): upload 2.5 GiB from a generator that yields 1 MiB chunks and is never held; download the same size from a sparse file on `rclone`. A timer samples `ProcessInfo.currentRss` every 250 ms. The test fails if the peak is more than 200 MiB above the value at the start. A second variant against the in-process server in "discard" mode sends `4 GiB + 1` bytes to prove the length and progress arithmetic. The memory test proves that the Dart client buffers no more than a few chunks; it does not prove anything about the server.

### 8.3 Download

```dart
Stream<List<int>> download(...) {
  late StreamController<List<int>> c;
  StreamSubscription<List<int>>? sub;
  c = StreamController<List<int>>(
    onListen: () async { /* send GET; on 200 subscribe: sub = body.listen(add + progress, onError, onDone: check length) */ },
    onPause: () => sub?.pause(),
    onResume: () => sub?.resume(),
    onCancel: () async { await sub?.cancel(); /* abort the request */ },
  );
  return c.stream;
}
```

A `StreamController` and not `async*`, again so that cancel and pause reach the socket at once. On a non-200 status the controller gets the mapped `StorageException` as an error and closes. `Content-Length` is compared with the count when the body ends (WD8.3). A server that answers with `Transfer-Encoding: chunked` has no length to compare; a dropped connection still surfaces as an error from `dart:io` (the chunked stream ends without the final chunk), mapped to `StorageNetworkError`. A test covers both forms.

`downloadStall` is a `Stream.timeout` on the body: it resets on every chunk, so a slow link that still moves bytes is fine.

## 9. Test connection (WD12)

`testRemoteStorage` runs unchanged. What each of its steps exercises on a server:

| Step | Requests | What can go wrong on WebDAV |
|---|---|---|
| list | `PROPFIND` d1 on the base path | 404 (base path), 401, 403, 405 (not a DAV address), 200 with HTML, hrefs that do not match |
| createFolder | `MKCOL .save-sync-test-<hex>/` | 403 (read-only share), 409, 405 on servers that do not allow dot names |
| writeFile | `PUT` 14 bytes | 507, 413, 403 |
| checkSize | `PROPFIND` d0 | missing `getcontentlength` (the size check passes: `size` null is accepted by the function) |
| renameFile | `PROPFIND` d0, `MOVE` `Overwrite: F` | servers that ignore `Overwrite`, 502 from a proxy that blocks `MOVE`, a `Destination` rewritten by a reverse proxy |
| renameFolder | same, with `/` | nginx without trailing slash (handled by 6), a proxy that rewrites `Destination` |
| deleteFile, deleteFolder | `DELETE` | 207, 409 on a collection without slash, 423 |

The `Destination` header is built from the same endpoint as the request URL, so a reverse proxy that serves the same address needs no special case. A proxy that rewrites the host breaks `MOVE` on the server side (the server refuses a `Destination` on a different host with 502). That is a known WebDAV problem with some proxy setups; the connection test shows it at "rename folder" with the message "The server is busy or had a problem", and `docs/webdav.md` explains the cause. A specific message would need the server's reply body, which this spec does not read and does not log.

`checkSize` accepts `size == null` (from `connection_test.dart`: `e.size != null && e.size != length` fails). This spec does not change that. A server that reports no size also passes `upload`'s own check with a log line (decision D5), so the two behave the same.

If an implementation of `testRemoteStorage` has to change to work with WebDAV, the change is made in `lib/platform/connection_test.dart` with a test, and is listed in section 11. At the time of writing no change is known to be needed.

## 10. Test strategy

### 10.1 Fake server and certificates

`FakeWebDavServer` (test only) is an `HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context)` with an in-memory tree, handling `PROPFIND`, `MKCOL`, `PUT`, `GET`, `HEAD`, `MOVE`, `DELETE`. It checks `Authorization` against one user and password, and records `(method, path, headers except Authorization)` so tests can assert `Overwrite: F`, `Depth`, `Content-Length`, and that no `DELETE` followed a dropped connection. It has switches, each on a method and a path pattern:

| Switch | Used by |
|---|---|
| `status(method, path, code)`: always answer with this status | status table tests |
| `answerBeforeBody(code)`: reply and keep the socket open while the client is still sending | 507 mid-upload |
| `dropAfter(bytes)`: close the socket after N body bytes (PUT) or after N sent bytes (GET) | dropped connection |
| `stall()`: accept and never answer, or stop sending in the middle of a body | limits |
| `style`: `prefixD`, `prefixLower`, `defaultNs`, `absoluteHref`, `lowerCasePercent`, `mixedPropstat`, `notReportingSize` | parsing |
| `rewriteBase(prefix)`: hrefs start with another path | WD5.5 |
| `redirect(from, to, code)` | WD9 |
| `discard`: count and drop PUT bodies, answer GET with a generated stream | large tests |
| `dtd`: answer with a `DOCTYPE` and an external entity | section 3.2 |

The fixtures in `test/fixtures/webdav/` are a test CA (`ca.pem`), and leaf certificates with keys signed by it: `server` (valid 20 years, for `localhost`, `127.0.0.1` and `::1`), `expired_server`, `wrong_host_server` (for `another.example`), and `other_server` (signed by a second authority the client does not trust). `tool/make_webdav_test_certs.py` regenerates them with the Python `cryptography` package (the authoring sandbox has no `openssl`). They are public test material and hold no secret that is used anywhere else; a note in the script says so. The client trusts the CA through `clientFactory`, which returns `HttpClient(context: SecurityContext(withTrustedRoots: false)..setTrustedCertificates('ca.pem'))`. A separate test starts the server with a certificate signed by another CA and checks `StorageOtherError` (certificate), and one with an expired leaf.

### 10.2 What runs where

| Test | Where |
|---|---|
| `remoteStorageContract` on `WebDavStorage` + `FakeWebDavServer` | `flutter test`, `check` job |
| Endpoint rules, encode/decode tables | `flutter test` |
| Multi-Status parser, with the styles of real servers saved as files in `test/fixtures/webdav/answers/` (Nextcloud, Apache, nginx dav-ext, rclone, Synology as far as they can be written from the server docs) | `flutter test` |
| Status and exception table (section 7.1), one test per row | `flutter test` |
| Redirects, limits, cancel in each state, dropped and stalled connections, early 507, wrong size, no size | `flutter test` |
| Leak test (WD13.3) | `flutter test` |
| `testRemoteStorage` against the fake server, and with `status(...)` on each step | `flutter test` |
| Contract and `testRemoteStorage` against `rclone serve webdav` | CI job `webdav-rclone` |
| Memory test, 2.5 GiB (`large`) | CI job `webdav-rclone` |

The saved answers are written by hand from the documentation and public examples of each server. They are not captures from live servers; `webdav-compat` replaces them with captures from the servers it runs in CI. The test file says so.

### 10.3 Leak test (WD13.3)

One sentinel user name and one password (`pw-SENTINEL-4c1d`), a log, and the fake server with each fault on. Every operation runs; the test collects all log entries (`InMemoryOperationLog` with redaction turned off in the test so the second line of defense does not hide a leak), `toString()`, `message` and `cause.toString()` of every exception. The password and the Base64 of `user:password` must be in none of them. The user name may be in `cause` text of no exception either. The test also makes the server echo the `Authorization` header in an error body, to show the body is not read into messages.

### 10.4 CI job `webdav-rclone`

The job downloads the `rclone` release binary (the same one that was run in the authoring sandbox, v1.68.2), starts it with the fixture certificate and a random password, waits until it answers, and runs:

```
WEBDAV_TEST_URL=https://127.0.0.1:8443/ WEBDAV_TEST_USER=test RUN_LARGE=1 \
  flutter test test/adapters/webdav_rclone_test.dart test/adapters/webdav_large_test.dart
```

The tests skip when `WEBDAV_TEST_URL` is unset (and the large ones unless `RUN_LARGE=1`), and fail when it is set and the server does not answer. Each contract test uses its own base folder (`t-<time>-<random>`), made with `MKCOL` through a storage on the server root. A Docker image was the first idea and was dropped: the binary runs the same in the sandbox and on the runner, with no container networking. The password is masked with `::add-mask::`; it shows in the process list of the runner, which is acceptable for a throwaway test server.

## 11. Decisions, open points and risks

Decisions (D1 and D2 are in section 3):

- **D3.** Basic authentication is sent preemptively on every request. No digest, no challenge round trip. Reason: an upload body cannot be replayed after a 401.
- **D4.** No redirect is followed except the same-URL-plus-slash case. Reason: `PUT` cannot be replayed, and the password must not follow a redirect to another host.
- **D5.** A server that reports no size after a `PUT` passes with a log line. A stricter rule (fail) would make that server unusable for the connection test, which also accepts a missing size. Open for the owner: say so if R4.4 should be strict.
- **D6.** 500 is transient (section 7.1).
- **D7.** `upload` does not write to a temporary name and rename. `push` already uploads into `.partial-` folders, and a rename per file would double the request count.
- **D9.** `createFolder` asks the server whether the folder exists before `MKCOL` (section 6). One extra small request per folder keeps the interface rule on servers that treat `MKCOL` as "make sure it exists".
- **D8.** Passwords are cached in the `WebDavStorage` object, cleared on 401 (WD4.2). Reading the `SecretStore` per request would cost a Secret Service round trip for each of 10,000 files.

Open points and risks:

1. **`dart:io` and early replies: spike done** (section 8.1). Results, from `spike/dart_io_put_behavior.dart` and `spike/dart_io_early_reply_timing.dart` (Dart 3.14.5, Linux, plain HTTP on loopback, raw-socket server):
   - (a) Early 507, server keeps reading: `done` and `close()` give 507 only after the last byte (all 50 or 100 MiB are sent first). Early 507 and the server closes: `addStream` throws `SocketException` (broken pipe), `close()` and `done` never complete. Handling in 8.1.
   - (b) Server drops the socket after 5 MiB: same as the closing case, a `SocketException` from `addStream` and a `close()` that hangs.
   - (c) Short stream: `addStream` completes, `close()` throws `HttpException: Content size below specified contentLength`. As the design assumed.
   - (d) `abort()` during the body: the transfer stops (the server's byte count stayed equal 400 ms later), `done` fails with the abort error, within about 1 ms of the call. `abort()` while waiting for the reply: `close()` fails at once. `HttpClient.close(force: true)` while connecting: `SocketException: Connection attempt cancelled` at once, but it cancels all requests of the client.
   - (e) `Stream.timeout` on a stalled response body throws after the limit, and leaving the `await for` closes the socket: the server saw the close.
   - Not covered by the spike: TLS (the spike used plain HTTP, because the sandbox has no `openssl`; TLS changes the error text, not the order of events, but the CI run should confirm), a real server's early replies, and Android.
   - Open: a quota check before a push (`quota-available-bytes`) would give a clear "no space" before any upload. It is not in this spec.
2. **Memory** of `dart:io` `addStream`: the claim that it holds one chunk is documented behavior but is checked by the `large` test, not assumed.
3. **CI recipe.** The commands of the `webdav-rclone` job were run in the authoring sandbox (rclone 1.68.2, same flags, same tests), and everything passed. The GitHub Actions job itself has not run yet; runner details (disk space for the 2.5 GiB file, `unzip`, the loopback address) are confirmed by its first run.
4. **`putReply` of 10 minutes** is a guess. `webdav-compat` tunes it on Nextcloud and Synology.
5. **Servers not tried.** Only the fake server and `rclone` run in this spec. Nextcloud, ownCloud, Apache, nginx and Synology behavior comes from their documentation (the trailing-slash rules in section 6, `Destination` handling) and is confirmed in `webdav-compat`. Listed here so nobody reads the passing contract suite as a compatibility claim.
6. **Reverse proxies that rewrite hrefs or `Destination`** are not handled (section 6.1, 9). They fail with a clear error instead of a wrong result.
7. **`testRemoteStorage` changes.** None needed. It passes unchanged against the fake server and `rclone`. The one finding from the rclone run (MKCOL on an existing folder answers 201) was fixed in `createFolder`, not in the test function (D9).
8. **Not included:** digest auth, bearer tokens, app-password creation help, `LOCK`, server-side `COPY`, `Range` requests and resume (each retry of a 4 GB file starts over; `push` can decide what to do), HTTP/2.

## 12. Results of the build

Measured in the authoring sandbox (Dart 3.14.5 and Flutter 3.50.4 on Linux x86_64, TLS on loopback):

| Check | Result |
|---|---|
| Contract suite, fake server | 21 of 21 |
| Contract suite, `rclone serve webdav` 1.68.2 | 21 of 21, after D9 |
| `testRemoteStorage` on both | passes, leaves nothing |
| Upload of 2.5 GiB to `rclone`, peak growth of resident memory | 23 MiB |
| Download of 2.5 GiB from `rclone`, peak growth | 14 MiB |
| Upload of 4 GiB + 1 byte to the discarding fake, peak growth | 9 MiB (the whole test run took 6 minutes) |
| 10,000-entry listing | under 2 seconds (fake server) |
| Whole suite | 1288 tests pass; `dart format` and `flutter analyze --fatal-infos` clean |

Findings during the build, beyond those of the spike: `abort()` makes `addStream` finish without an error, so the pipeline checks the cancel token before it compares byte counts (otherwise a cancel read as "stream too short"); `HttpResponse.bufferOutput` must be off in a fake server that wants a body to arrive in pieces; the fake server must finish an aborted `PUT` before it handles the cleanup `DELETE`, as a real server does.

Not run: the Actions job, a real Nextcloud, Apache, nginx or Synology, Android, and `docs/manual-tests/webdav-remote.md`.
