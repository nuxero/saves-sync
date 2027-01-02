# WebDAV remotes

How Save Sync talks to a WebDAV server (specs `webdav-remote` and `webdav-tls`). Covers HTTPS servers, servers with a certificate the user trusts for one remote (self-signed or from a private authority), and, after a warning, plain `http://` servers on a home network.

## What a server must support

RFC 4918 `PROPFIND` (`Depth: 0` and `Depth: 1`), `MKCOL`, `PUT`, `GET`, `HEAD`, `MOVE` with `Overwrite: F`, and `DELETE`, behind HTTP Basic authentication, over HTTPS or, when the user confirmed it, plain HTTP. The app sends no other method (`COPY`, `LOCK`, `PROPPATCH` and `REPORT` are never used).

Tested in CI against `rclone serve webdav`, Apache `mod_dav_fs`, nginx with `dav-ext`, and Nextcloud, and in every test run against an in-process fake server. ownCloud and Synology are to be checked by hand and have not been checked yet. See "Server compatibility" below for versions, settings and differences.

## Address and base path

- **Server URL.** Must start with `https://` (or `http://`, see "Plain HTTP" below), have a host, and hold no user name, password, `?` or `#`. The path is kept as typed, so you can paste what the server shows, such as `https://cloud.example.com/remote.php/dav/files/me`. A trailing `/` is added.
- **Base path.** Optional. Typed as plain text, **not** percent-encoded: `My Saves/Games`, not `My%20Saves/Games`. A `%` means a percent sign. Empty parts are dropped. `.` and `..` are refused.
- **User name and password.** The user name cannot contain `:`. The password is read from the secret store (`docs/secrets.md`) when the first request is made and kept in memory while the remote object lives. A 401 answer drops it, so a corrected password is read on the next call.

Every file and folder name is encoded as one URL segment: all bytes except `A-Z a-z 0-9 - . _ ~` become `%XX` of their UTF-8 form. A space is `%20`. Names are never normalized (case, Unicode form and trailing dots stay as they are).

## What is sent

| Operation | Request |
|---|---|
| list | `PROPFIND`, `Depth: 1`, asks for `resourcetype`, `getcontentlength`, `getlastmodified` |
| stat | `PROPFIND`, `Depth: 0` |
| create folder | a `PROPFIND` first (`rclone` answers 201 for a folder that exists), then `MKCOL` with a trailing `/` |
| upload | `PUT` with `Content-Length`, never chunked, streamed. Then a `PROPFIND` (or `HEAD`) to check the stored size |
| download | `GET` with `Accept-Encoding: identity`, streamed |
| rename | `PROPFIND` for the type, a `PROPFIND` on the destination (refused if it exists, so a server that ignores `Overwrite: F` cannot replace a snapshot), then `MOVE`, `Overwrite: F`, absolute `Destination` (trailing `/` for folders) |
| delete | `DELETE` (retried once with a trailing `/` when a server answers 409 for a folder) |

`Authorization: Basic …` goes on every request from the start. The app does not wait for a 401, because an upload body cannot be sent twice.

The app never sends the header to another host. It does not follow redirects, with one exception: when the server redirects to the same address with a `/` added at the end (many servers do this for folders), the request is repeated once.

## Errors and retries

| What happened | What the app reports |
|---|---|
| 401 | wrong user name or password |
| 403 | the account may not do that (check permissions and base path) |
| no password saved, or the keyring is locked | open the remote and enter the password again |
| 404 | not found, or "base path not found" when the base path itself is missing |
| 405 on `MKCOL` | the folder exists |
| 409 on `MKCOL`, `PUT`, `MOVE` | the parent folder is missing |
| 412 on `MOVE` | the destination exists |
| 413, 507 | no space left or file too big |
| 423 | locked on the server |
| 408, 425, 429, 500, 502, 503, 504, connection reset, timeout, download cut short | **network error: the only kind the sync engine retries** |
| untrusted, expired or wrong-host certificate, no pin | not retried: the user can check and trust the certificate |
| pinned remote, the server shows another certificate | not retried: the certificate changed |
| `http://` remote without a confirmation | not retried, nothing sent: confirm or use `https://` |
| `http://` redirected to `https://` | not retried: change the address |

The client does not retry by itself. The retry loop is `withRetry` in `lib/engine/retry.dart`. It retries a network error up to 3 times after the first attempt (4 attempts in all), waiting 1 s, 2 s and 4 s, then rethrows the last error. Every other error is rethrown at once. It wraps one call of `RemoteStorage`, never a whole operation, and each repeat writes one `engine.retry` warning to the operation log (the operation, the attempt, the wait and the error type, no message or URL). Repeating `list`, `stat`, `download` and `upload` is safe. After a lost reply a repeated `createFolder` can say "exists", and a repeated `rename` or `delete` can say "not found", because the first try may have worked. The sync engine must check with `stat` before it treats those as failures. Push does: `createFolderOnce`, `renameChecked` and `deleteTree` in `lib/engine/remote_ops.dart` decide with `stat`, and every `upload` of a push is wrapped in `withRetry` with a fresh read stream.

Time limits: 15 s to connect (including the TLS handshake), 60 s for the reply headers, 10 min for the reply to a `PUT` after the last byte, 60 s without a received byte during a download.

A server that closes the connection right after answering 413 or 507 hides that answer from the client (a limit of `dart:io`). The app then reports a broken connection after checking that the account and folder are fine. A server that keeps reading until the body is complete gives the "no space" message.

## Plain HTTP

An `http://` address is accepted, but the app sends nothing to it until the user confirms, for that remote, that the password and saves travel unencrypted (R2.6). The confirmation is saved with the remote and counts only for the same scheme, host and port: editing the address to another host or port asks again. Without it, every operation fails with "This remote uses http://…" before any connection is opened, and the password is not even read from the secret store.

What plain HTTP means:

- Anyone on the network path (the Wi-Fi, a shared network, the router) can read the `Authorization` header, which is the user name and password in Base64, and every save file, and can change files on the way.
- An HTTP proxy set with `http_proxy` on Linux also receives the header.
- Use it only on a network you control, with a password that is used for nothing else.

When an `http://` server redirects to `https://` on the same host, the app does not follow and says "The server only accepts https://". Change the address of the remote. The app does not switch silently, so the user knows the first request went unencrypted.

## Certificates the system does not trust

When a server's certificate fails the system's checks (self-signed, signed by an authority the system does not know, expired, or for another host name), the app does not just fail. It reports the certificate so the remote screen can ask the user: the SHA-256 fingerprint, the subject, the issuer and the validity dates. Nothing has been sent at that point, not even the password.

When the user trusts it, the remote saves a **pin**: the fingerprint of that exact certificate, for that address (scheme, host and port). From then on:

- The app accepts **only** that certificate for the remote, on every connection, including every upload and download. It no longer asks the system, so even a certificate a public authority issued for the same name is refused.
- The host name and the dates of the pinned certificate are not checked. Home servers are often reached by IP address, and self-signed certificates expire without anyone renewing them. The fingerprint is what the user checked. The remote screen shows when the pinned certificate has expired.
- Editing the address to another host, port or to `http://` drops the pin.

### When the certificate changes

A renewed certificate has another fingerprint. Every call then fails with "The server's certificate changed since you trusted it", with both certificates, until the user decides. The app never replaces the pin by itself. The user can:

- compare the new fingerprint with the server and trust the new certificate, or
- remove the pin ("stop trusting the saved certificate"), for example after moving the server to a certificate from a public authority such as Let's Encrypt. The system's checks apply again.

A push that is running when the certificate changes fails, and its partial snapshot stays on the server, because the app refuses every request to it. The next push or the cleanup of old partial snapshots removes it.

### Reading a server's fingerprint

Compare the fingerprint the app shows (32 pairs like `AB:CD:…`) with the server before you trust it:

- On the server, or any machine with the certificate file: `openssl x509 -noout -fingerprint -sha256 -in cert.pem`.
- From another machine on the same network: `openssl s_client -connect nas.local:5006 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256`. This only helps if that machine's path to the server is not the one you suspect.
- Synology DSM: Control Panel > Security > Certificate shows the certificate; export it and use the first command. Nextcloud's own certificate is the web server's (Apache or nginx).

What the pin protects against: once the right certificate is trusted, someone on the network cannot put another certificate in front of the server. What it does not protect against: the first trust (if an attacker is in the path at that moment, you see their certificate; that is why you compare), a stolen server key, and an expired certificate that keeps working.

## Server compatibility

Spec `webdav-compat`. "CI" means the CI job `webdav-compat` runs the `RemoteStorage` contract, "Test connection", names with special characters, the snapshot layout, cut connections and a 2.5 GiB file against that server on every pull request. The answers each server gave are saved in `test/fixtures/webdav/answers/<server>/`.

| Server | Version | Tested | Server URL | Settings to change | Result |
|---|---|---|---|---|---|
| rclone serve webdav | 1.68.2 | CI | `https://host:port/` | none | works |
| Apache httpd `mod_dav_fs` | 2.4.72 (Debian 12) | CI | `https://host/<location>/` | `LimitRequestBody 0` (the default since 2.4.54 refuses bodies over 1 GiB with 413) | works |
| nginx `dav` + `dav-ext` | 1.22.1, dav-ext 3.0.0 (Debian 12) | CI | `https://host/<location>/` | `client_max_body_size 0` (default 1 MiB), `create_full_put_path off`, the `dav-ext` module for `PROPFIND` | **not usable**: listings leave out names that start with a dot, so "Test connection" fails (see below) |
| Nextcloud | 35.0.4 | CI (plain HTTP) | `https://host/remote.php/dav/files/<user-id>/` | the web server's upload limit (`APACHE_BODY_LIMIT` in the Docker image, default 1 GiB) | works; refuses file names ending in `.part` |
| ownCloud | — | by hand | `https://host/remote.php/dav/files/<user>/` | — | not checked yet |
| Synology DSM | — | by hand | `https://host:5006/<shared folder>/` | WebDAV Server package, HTTPS port | not checked yet |

What each server does where they differ, and what the app does about it:

| Behavior | rclone | Apache | nginx | Nextcloud | App |
|---|---|---|---|---|---|
| `href` encoding | upper-case hex, `; = & + @ :` raw | lower-case hex, `( ) ' ; = & + @ :` raw | upper-case hex, `( ) ' ; = & + @ :` raw | lower-case hex, `( ) @ :` raw | compares decoded names |
| Folder without `/` (`PROPFIND`, `DELETE`, `MOVE`, `GET`) | answered | 301 to the address with `/`, with its own encoding | `PROPFIND` answered, `DELETE` 409, `MOVE` 400, `GET` 301 | answered | always sends `/` for folders; follows a 301 that only adds `/`, comparing decoded names |
| `MKCOL` of an existing folder | 201 | 405 | 405 | 405 | checks with `PROPFIND` first |
| `MKCOL` without `/` | 201 | 201 | 409 | 201 | always sends `/` |
| `PUT` into a missing folder | 409 | 409 | **500** | 404 | after a 500, checks the folder and reports "not found" when it is missing |
| `MOVE` onto an existing target, `Overwrite: F` | 412, target kept | 412 | 412 | 412 | checks the target first, then relies on 412. On a server that ignores `Overwrite: F`, a target that another client creates between the check and the `MOVE` can still be replaced |
| Names starting with `.` in a listing | listed | listed | **left out** | listed | "Test connection" fails at "list shows the new folder" |
| Unicode form of names | as sent | as sent | as sent | **NFC** in listings | listings show the server's form; a file pushed as `e` + U+0301 is pulled as `é` |
| Names refused | none | none | none | `*.part` (400, "forbidden file type") | "The server does not accept this file or folder name" |
| `getcontentlength` on folders | absent | in a 404 `propstat` | absent | absent | folder size is null |
| Chunked `PUT` (the app never sends one) | accepted | accepted | accepted | accepted | sends `Content-Length` always |
| Partial file after a cut `PUT` | kept (the part that arrived) | none | none | none | the sync engine deletes the partial snapshot (R4.9) |
| Time after the last byte of a 2.5 GiB `PUT` | 74 ms | 81 ms | 74 ms | 23 s (assembles the file) | waits up to 10 min |

Measured in the authoring sandbox (loopback, same versions as CI). The CI runs print the same numbers.

### Nextcloud

- Use `https://<host>/remote.php/dav/files/<user-id>/` as the server URL. `<user-id>` is the account's user ID, which is not always the login name (for example with LDAP or e-mail login). The Files app shows the exact address under Files settings > WebDAV.
- The older address `https://<host>/remote.php/webdav/` works too, and is tested.
- An account with two-factor login needs an app password: Settings > Security > Devices & sessions > Create new app password.
- Nextcloud refuses files whose names end in `.part`. A game that writes such files cannot be pushed to Nextcloud.
- Large uploads: the web server in front of Nextcloud must accept them (`LimitRequestBody` for Apache, `client_max_body_size` for nginx, `APACHE_BODY_LIMIT` in the official Docker image). After the last byte Nextcloud needs some seconds per GiB to finish the file.

### Apache `mod_dav_fs`

A minimal share is in `tool/webdav-servers/apache/httpd.conf`: `Dav On` on a directory, Basic authentication, TLS, and `LimitRequestBody 0`.

### nginx with `dav-ext`

The `dav-ext` module leaves names that start with a dot out of `PROPFIND` listings, while `GET` and `Depth: 0` still find them. The app cannot see partial snapshots (`.partial-…`) there, and a snapshot of a save folder that holds a dot file would look as if the file were missing, so a pull would delete it locally (the local backup would still have it). "Test connection" checks for this and fails with "The server leaves names that start with a dot out of folder listings". Use another server. The rest works: `tool/webdav-servers/nginx/nginx.conf` passes every other test.

### Checking a server by hand

`docs/manual-tests/webdav-compat.md` runs the same tests against any server and adds a row here.

## Servers behind a reverse proxy

A proxy that changes the path in `href` answers, or the host in a `MOVE` `Destination`, breaks listing or renaming. A listing whose entries do not match the request is reported as an error and never as an empty folder. The "Test connection" step that fails shows which one.

## Tests

- `webdav_tls_test.dart` and `webdav_plain_http_test.dart` run the contract over a pinned self-signed certificate and over confirmed plain HTTP, and check every trust rule. The fixtures include self-signed certificates and, for each certificate, its SHA-256 written by the Python script (`<stem>.sha256`), so the Dart fingerprint is checked against a second implementation. `tool/make_webdav_test_certs.py --only self_signed` regenerates the self-signed files without touching the others.
- CI job `webdav-tls` runs `webdav_tls_rclone_test.dart`, which starts `rclone serve webdav` itself: with `self_signed`, again with `self_signed_renewed` on the same port, and without TLS. To run it by hand, set `WEBDAV_RCLONE_BIN` to the `rclone` binary.

- `flutter test` runs the shared `RemoteStorage` contract against an in-process HTTPS server with fault switches (`test/fakes/fake_webdav_server.dart`).
- The server uses a test certificate authority in `test/fixtures/webdav/`. `tool/make_webdav_test_certs.py` regenerates it (needs the Python `cryptography` package). The keys are public test material.
- CI job `webdav-compat` runs `webdav_server_test.dart` and the large-file memory test (`RUN_LARGE=1`) against rclone, Apache, nginx and Nextcloud, then captures their answers with `tool/webdav_capture.dart` and parses them. `tool/webdav-servers/start.sh <server>` starts one of them on a machine with Docker (rclone needs no Docker) and prints the variables the tests read: `vars="$(tool/webdav-servers/start.sh apache)" && eval "$vars" && flutter test test/adapters/webdav_server_test.dart`, then `tool/webdav-servers/stop.sh apache`. Chaining with `&&` runs the tests only when the start worked, so they never use the variables of a server started earlier in the same shell.
- `snapshot_listing_server_test.dart` (spec `snapshot-listing`) runs in the same CI job: look-alike snapshot names, a missing game folder and base path, 10,000 files in 5 snapshots (about 10,000 `PUT`s, 4 at once), and a wrong password. `SNAPSHOT_LISTING_FILES` sets the files per snapshot (default 2,000).
- `webdav_answers_test.dart` (in `flutter test`) serves every saved answer back through the fake server and checks that `list` and `stat` read it.
