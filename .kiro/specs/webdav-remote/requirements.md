# Requirements: webdav-remote

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed specs `project-foundation` and `folder-access` defined the `RemoteStorage` interface, `RelPath`, `CancelToken` and the `StorageException` family in `lib/platform/`, the shared `testRemoteStorage` function, and `StorageFolderRemote`, the storage folder implementation that this spec must behave like. The completed spec `secret-store` implemented `SecretStore`; this spec only reads passwords through the interface and tests with `FakeSecretStore`.

## Scope

In scope: `WebDavStorage`, an implementation of `RemoteStorage` over WebDAV (RFC 4918) with Basic authentication over HTTPS, for servers whose certificate the operating system already trusts; URL and path rules; PROPFIND parsing; size check after upload; error mapping and the list of transient failures; the WebDAV part of "Test connection"; a function that builds the storage from a `WebDavRemote` model; tests, including a local HTTPS server and `rclone serve webdav` in CI; documentation.

Out of scope: `http://` URLs and self-signed or pinned certificates (`webdav-tls`), other server types and server-specific fixes beyond what the connection test finds (`webdav-compat`), `SecretStore` implementations, the retry loop and building a remote from the saved configuration (`snapshot-listing`), push and pull (`push`, `pull`), any screen (`remotes-ui`), Flatpak and AppImage files.

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### WD1. One interface

**User story:** As a developer, I want a WebDAV remote that the sync engine cannot tell apart from a storage folder remote.

1.1 `WebDavStorage` SHALL implement `RemoteStorage` and SHALL pass the shared `remoteStorageContract` suite, the same suite that `StorageFolderRemote` passes. (Traces to: 10.7)
1.2 Code outside `lib/adapters/` and `main.dart` SHALL use only the `RemoteStorage` interface.
1.3 THE only code change in `lib/platform/` SHALL be a `reason` on `StorageAuthFailed` (WD10.2), plus a doc comment on `RemoteStorage.upload` that says an implementation checks the stored size where the server allows it (WD7.4). `RemoteStorage` SHALL keep its seven methods unchanged. `FakeRemoteStorage` SHALL change only if the contract suite needs it. THE `remoteStorageContract` function SHALL accept a factory that returns a `Future`, because a WebDAV test must create its base folder on the server first; existing callers SHALL keep working.
1.4 `createWebDavStorage(WebDavRemote, {SecretStore, OperationLog})` SHALL build a `WebDavStorage` from the saved model. THIS spec SHALL NOT add a provider or read the configuration: `snapshot-listing` chooses the remote for a game.

### WD2. HTTP client

**User story:** As a developer, I want streaming transfers of files up to 4 GB with no extra moving parts.

2.1 THE client SHALL be a thin layer on `dart:io` `HttpClient` (decision D1). THE only new package dependency SHALL be `xml` (decision D2). (Traces to: 10.1)
2.2 THE client SHALL speak HTTP/1.1 over TLS, validate the server certificate with the system trust store, and expose no switch to turn validation off. (Traces to: 2.8)
2.3 FOR tests, THE constructor SHALL accept an `HttpClient Function()` factory, so a test can trust a test certificate authority. IT SHALL be the only place where trust is configurable.

### WD3. Server URL and base path

**User story:** As a user, I want to type the address of my server and an optional folder, and have them work whatever characters they hold.

3.1 A pure function `parseWebDavEndpoint(url, basePath)` in `lib/domain/rules/` SHALL validate the two inputs and return either a `WebDavEndpoint` or a plain-language error. The UI spec can reuse it. (Traces to: 2.3)
3.2 THE URL SHALL use the `https` scheme, have a host, and have no user info, query or fragment. An `http://` URL SHALL be rejected with a message that asks for `https://`. (`webdav-tls` replaces this rejection with the confirmation of R2.6.) A user info part SHALL be rejected with a message that names the user name and password fields, so credentials are never in a URL that could be logged.
3.3 THE URL path SHALL be kept as the user typed it, with percent-encoding left as it is, and a trailing slash SHALL be added when missing. This lets a user paste a URL that a server shows, such as a Nextcloud `.../remote.php/dav/files/<user>`.
3.4 THE base path SHALL be plain text, not percent-encoded. IT SHALL be split on `/`, empty segments dropped, and any segment that is `.` or `..` rejected. A `%` in it SHALL mean a literal percent sign. THE UI spec SHALL say this next to the field.
3.5 Each `RelPath` segment, and each base path segment, SHALL be encoded as one URL path segment: every byte except `A-Z a-z 0-9 - . _ ~` becomes `%XX` of its UTF-8 bytes. A space SHALL be `%20`, never `+`. Names with `#`, `?`, `%`, `+`, `&`, `;`, quotes, non-ASCII text and characters outside the Basic Multilingual Plane SHALL round-trip. (Traces to: 2.3)
3.6 A name SHALL never be normalized in any other way: case, Unicode form and trailing dots stay as given.

### WD4. Authentication

**User story:** As a user, I want my user name and password to be sent safely and never end up in a log.

4.1 EVERY request SHALL carry `Authorization: Basic base64(utf8(username ":" password))` from its first byte (preemptive). THE client SHALL NOT wait for a 401 challenge, because an upload body cannot be replayed. A user name that contains `:` SHALL be rejected when the storage is created.
4.2 THE password SHALL be read through `SecretStore.readPassword(remote.id)` on the first request and kept in memory for the life of the `WebDavStorage` object. A 401 reply SHALL clear it, so the next call reads it again.
4.3 WHEN no password is stored, or the `SecretStore` throws a `SecretStoreException`, THE call SHALL throw `StorageAuthFailed` with reason `passwordUnavailable` and a message that tells the user to open the remote and enter the password. No request SHALL be sent. (Traces to: 10.4)
4.4 THE `Authorization` header SHALL be sent only to the host and port of the configured URL. THE client SHALL follow no redirect to another origin (WD9). (Traces to: 9.3, 9.5)
4.5 THE password, the `Authorization` header and the user name SHALL NOT appear in any log entry, exception message or `cause` text. (Traces to: 9.3)

### WD5. Listing and stat

**User story:** As the sync engine, I want a folder listing that is correct whatever the server writes in its answer.

5.1 `list(path)` SHALL send `PROPFIND` with `Depth: 1` and a body that asks only for `resourcetype`, `getcontentlength` and `getlastmodified`. IT SHALL return the direct children, without the folder itself. `stat(path)` SHALL send `Depth: 0`. THE client SHALL never send `Depth: infinity`.
5.2 THE client SHALL accept a 207 Multi-Status answer with any XML namespace prefix, with the properties in one `propstat` or several, with the status `200` or `404` per `propstat`, and with an `href` that is a path or an absolute URL, percent-encoded in upper or lower case.
5.3 EACH `href` SHALL be percent-decoded as UTF-8 and compared with the request path by segments. An entry SHALL be the folder itself when its segments equal the request's. IT SHALL be a child when it has exactly one more segment. Any other entry SHALL be skipped. (Traces to: 2.3)
5.4 A child whose decoded name is not a valid `RelPath` segment (`..`, or one that holds `/` or NUL after decoding) SHALL be skipped and counted, and the count SHALL be logged as `webdav.list_skipped` with no names in it. Skipping is how a hostile listing cannot reach outside the base path. (Traces to: 9.5)
5.5 WHEN the answer holds neither the folder itself nor any child, `list` SHALL throw `StorageOtherError` ("The server's answer could not be read"). IT SHALL NOT return an empty list, because an empty list reads as "no snapshots" in `pull`.
5.6 A child SHALL be a directory when `resourcetype` holds `collection`, and a file otherwise. `size` SHALL be the `getcontentlength` value for files, and null for folders or when it is missing or not a non-negative integer. `modified` SHALL be parsed from `getlastmodified` (RFC 1123) and be null when it cannot be parsed.
5.7 `stat` SHALL return null on 404. WHEN `stat` is called on a collection without its trailing slash and the server answers with a redirect that only adds the slash, THE client SHALL repeat the request once with the slash (WD9.2).
5.8 A PROPFIND answer SHALL be read up to 64 MiB. A longer answer SHALL throw `StorageOtherError`. A listing of 10,000 entries SHALL parse in under 2 seconds on the CI machine. (Traces to: 10.2)

### WD6. Folders, rename and delete

**User story:** As the sync engine, I want folder operations to fail in the way the interface says.

6.1 `createFolder` SHALL first check with `PROPFIND` `Depth: 0` that the folder does not exist, and throw `StorageAlreadyExists` when it does, because some servers (`rclone serve webdav`) answer 201 to a `MKCOL` of an existing folder. IT SHALL then send `MKCOL` with a trailing slash. 201 SHALL be success. 405 SHALL throw `StorageAlreadyExists`. 409 SHALL throw `StorageNotFound` (the parent is missing). (Traces to: 10.7)
6.2 `rename` SHALL first read the type of the source with `PROPFIND` `Depth: 0`, so that a collection is addressed with a trailing slash in both the source and the `Destination` header (some servers require it). IT SHALL then send `MOVE` with `Overwrite: F` and an absolute `Destination`. 201 and 204 SHALL be success. 404 SHALL throw `StorageNotFound`, 409 SHALL throw `StorageNotFound` (the destination's parent is missing), and 412 SHALL throw `StorageAlreadyExists`. (Traces to: 4.3, 4.7)
6.3 `delete` SHALL send `DELETE`. 200, 202 and 204 SHALL be success. 404 SHALL throw `StorageNotFound`. A 207 answer SHALL be treated as a failure, because it means some members were not deleted: `StorageOtherError`. (Traces to: 4.9, 7.2)
6.4 THE client SHALL NOT send `COPY`, `LOCK`, `PROPPATCH` or `REPORT`.

### WD7. Upload

**User story:** As the sync engine, I want an upload that streams, that I can check, and that leaves nothing behind when it fails.

7.1 `upload` SHALL send `PUT` with `Content-Length` equal to `length`, and SHALL NOT use chunked encoding. 200, 201 and 204 SHALL be success. (Traces to: 10.1)
7.2 THE body SHALL stream from the caller's stream to the socket with back-pressure. THE client SHALL hold at most one chunk of the caller's stream, plus the platform's socket buffer, in memory at a time. (Traces to: 10.1)
7.3 WHEN the stream delivers more than `length` bytes, THE client SHALL stop at once without sending the extra bytes. WHEN it delivers fewer, THE client SHALL abort the request. BOTH cases SHALL throw `StorageOtherError`, and SHALL try to delete the incomplete file (WD7.5).
7.4 AFTER a successful `PUT`, THE client SHALL read the file's size with `PROPFIND` `Depth: 0` and compare it with `length`. WHEN they differ, it SHALL try to delete the file and throw `StorageOtherError` ("The server stored N bytes instead of M"). WHEN the server does not report a size, THE client SHALL try `HEAD` and its `Content-Length`. WHEN neither gives a size, THE upload SHALL succeed and THE client SHALL log `webdav.size_unverified` once per `WebDavStorage` object (decision D5). (Traces to: 4.4)
7.5 AFTER a cancel or a length error that comes after the first body byte was written, THE client SHALL send one `DELETE` for the file, with a 5 second limit, ignoring errors, so that a server that keeps a truncated file does not keep it. Before the `DELETE`, THE client SHALL run one `PROPFIND` `Depth: 0` on the path, and SHALL send the `DELETE` only when the path is a file or missing. A folder was there before, because a `PUT` never makes one. WHEN the `PROPFIND` fails, the type is unknown and THE client SHALL NOT send the `DELETE`, because it could remove a whole folder. WHEN the cancel or the error comes before the first body byte (for example while connecting), THE server has not touched the destination, and THE client SHALL NOT send any cleanup request. AFTER a network error it SHALL NOT, because the connection is probably gone and the caller retries the same `PUT` or deletes the partial snapshot (R4.9).
7.6 `onProgress` SHALL receive the number of bytes handed to the socket, never more than `length`, rising only, and `length` after the server's success reply.
7.7 WHEN the server answers 413 or 507 and the reply reaches the client, THE call SHALL throw `StorageOtherError` with the no-space message of WD10.1. `dart:io` shows a reply that comes before the end of the body only when the server keeps reading until the whole body is sent. WHEN the server answers and closes the socket, THE client sees a write error. THE client SHALL then abort the request without waiting for `close()` (which does not complete), run one `PROPFIND` `Depth: 0` on the parent folder, and report a 401, 403 or 404 from it as that error and anything else as `StorageNetworkError` (design 8.1). (Traces to: 10.4)

### WD8. Download

**User story:** As the sync engine, I want a download that streams and tells me if it stopped early.

8.1 `download` SHALL send `GET` and stream the body without buffering it. THE client SHALL turn off automatic decompression and send `Accept-Encoding: identity`, so that bytes and counts equal the stored file. (Traces to: 10.1)
8.2 Errors, including 404 and authentication errors, SHALL arrive through the stream, as the interface says. `onProgress` SHALL receive the total number of bytes received so far.
8.3 WHEN the server sent a `Content-Length` and the body ends with fewer bytes, THE stream SHALL end with a `StorageNetworkError`. A body that ends early SHALL never look like a complete file.
8.4 WHEN the listener cancels the subscription or the token is cancelled, THE client SHALL close the connection, release the socket, and (for a token) end the stream with `StorageCancelled`.

### WD9. Redirects

**User story:** As a user, I want a clear message when my URL is slightly wrong, and no password sent to a stranger.

9.1 THE client SHALL NOT follow redirects automatically.
9.2 WHEN a `PROPFIND`, `MKCOL`, `DELETE` or `GET` reply is 301, 302, 307 or 308 and its `Location` is the same URL with a `/` added at the end, on the same scheme, host and port, THE client SHALL repeat the request once with that URL. For every other redirect (another host, `http://`, another path) THE call SHALL throw `StorageOtherError` with a message that says the server moved the address and asks the user to check the URL. No `Authorization` header SHALL go to the new address.
9.3 `PUT` and `MOVE` SHALL never be repeated after a redirect.

### WD10. Errors

**User story:** As a user, I want to know what went wrong and what to do.

10.1 THE mapping of replies and failures SHALL be the table in design section 7. Every `message` SHALL be plain language, SHALL name an action where the user has one, and SHALL contain no URL, host, user name, password, header or response body. THE host name MAY be named only in the message for a failed connection ("Could not reach the server"), because the user needs it to check the address; it is not in the log. (Traces to: 10.4, 9.3)
10.2 `StorageAuthFailed` SHALL gain `reason` with `credentials` (HTTP 401: wrong user name or password), `forbidden` (HTTP 403: the account may not do this) and `passwordUnavailable` (WD4.3). THE default SHALL be `credentials`, so existing code keeps working. (Traces to: 10.4)
10.3 THE following SHALL be transient, thrown as `StorageNetworkError`, and nothing else SHALL be: HTTP 408, 425, 429, 500, 502, 503 and 504; a connection that fails to open, resets, closes early or times out (`SocketException`, `HttpException`, `TimeoutException`, `TlsException` that is not a certificate problem); a download that ends short (WD8.3). (Traces to: 10.3)
10.4 A certificate that the system does not trust, is expired or does not match the host SHALL throw `StorageOtherError` ("The server's certificate is not trusted"), not `StorageNetworkError`, because a retry cannot fix it.
10.5 THE client SHALL NOT retry any request itself. Retrying (R10.3) belongs to `snapshot-listing`. THE design SHALL tell which operations are safe to repeat (design section 7.2).
10.6 A reply of 404 for the base path itself (a call on `RelPath.root`) SHALL give a message about the base path, not about a missing file.

### WD11. Time limits and cancel

**User story:** As a user, I want a stuck server to turn into an error, and a cancel to take effect quickly.

11.1 THE client SHALL use these limits (constructor parameters with these defaults): 15 seconds to connect, 60 seconds to receive the reply headers for requests other than `PUT`, 10 minutes to receive the reply to a `PUT` after the last body byte, 60 seconds without any received byte during a download, and 3 seconds for an idle pooled connection. A limit that passes SHALL throw `StorageNetworkError`.
11.2 `CancelToken.cancel` SHALL end the call within 1 second in every state: waiting for a connection, sending, waiting for a reply, or receiving. It SHALL throw `StorageCancelled`, and the request SHALL be aborted.
11.3 A token that is already cancelled SHALL throw `StorageCancelled` before any request is sent.

### WD12. Test connection

**User story:** As a user, I want "Test connection" to tell me if my server works for this app.

12.1 `testRemoteStorage` from `folder-access` SHALL pass against `WebDavStorage` on `rclone serve webdav` and on the in-process server of WD14, with no change to its steps.
12.2 ANY change that this spec finds necessary in `testRemoteStorage` SHALL be listed in design section 11 with the server and step that needed it. Changes that are specific to one server product belong to `webdav-compat`.
12.3 EACH failing step SHALL carry a `StorageException` whose message is one of WD10, so the UI can show the step and the action.

### WD13. Logging

13.1 EVERY call that ends in an error SHALL write one `OperationLog` entry at level `warning` with operation `webdav.request`, and fields `method`, `status` (or `none`) and `error` (the exception type name). Successful calls SHALL NOT be logged, so that a push of 10,000 files does not fill the 1 MiB log. (Traces to: 10.5)
13.2 NO log field SHALL hold a URL, a path, a header, a user name or a password. (Traces to: 9.3)
13.3 A leak test SHALL send a sentinel password and user name through every operation, every error and every log call, and find them in no log line, exception text or `cause.toString()`.

### WD14. Tests

14.1 `remoteStorageContract` SHALL run against `WebDavStorage` talking to an in-process HTTPS server in `test/fakes/` (`FakeWebDavServer`), over loopback with a test certificate authority checked into `test/fixtures/` (design section 10.1). (Traces to: 10.7)
14.2 THE same contract SHALL run in CI against `rclone serve webdav` over HTTPS in a container, in a separate job. (Traces to: 10.7)
14.3 THE tests SHALL cover: names with spaces, `#`, `?`, `%`, `+`, `&`, non-ASCII text and an emoji, at every level of a path; a listing with prefixed and unprefixed namespaces, absolute and relative `href`s, lower-case percent-encoding, a `404` `propstat`, a base path that the server rewrites, a missing self entry, a hostile `href` (`..`, encoded `/`); each status in the table of design section 7; a redirect that adds a slash, and every other redirect; a server that answers 507 and keeps reading, and one that answers 507 and closes the socket; a server that closes the connection in the middle of a `PUT` and of a `GET`; a server that stops sending; every time limit with an injected short value; a cancel in every state of WD11.2; a wrong size after `PUT`; a server that reports no size.
14.4 A STREAMING test SHALL upload and download a file larger than 2 GiB (the `rclone` job, and the in-process server with a generated stream that is never stored) and check that the resident memory of the test process stays under 200 MiB above its start value. WHERE the CI machine cannot hold the file, the test SHALL use a generated stream and a discarding server, and the design SHALL explain what it proves. (Traces to: 10.1)
14.5 A DROPPED-connection test SHALL close the socket after half of a `PUT` and check: `StorageNetworkError`, no `DELETE` sent, and a second `upload` of the same path on a good connection succeeds and replaces the file.
14.6 THE layer test SHALL keep passing. `flutter analyze --fatal-infos` and `dart format` SHALL pass.

### WD15. Documentation

15.1 `docs/webdav.md` SHALL describe: which methods and headers the app sends, the URL and base path rules (WD3), what the app does with redirects, the transient and non-transient failures, and what a server must support. (Traces to: 10.7)
15.2 `docs/manual-tests/webdav-remote.md` SHALL describe a check against one real server (Nextcloud or Synology) and against a server with a wrong password, a non-trusted certificate and an address that moves.
15.3 THE README SHALL list the new dependency (`xml`) and the new files.
