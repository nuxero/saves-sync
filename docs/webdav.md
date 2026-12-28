# WebDAV remotes

How Save Sync talks to a WebDAV server (spec `webdav-remote`). Covers HTTPS servers whose certificate the system already trusts. `http://` and self-signed certificates come in the `webdav-tls` spec.

## What a server must support

RFC 4918 `PROPFIND` (`Depth: 0` and `Depth: 1`), `MKCOL`, `PUT`, `GET`, `HEAD`, `MOVE` with `Overwrite: F`, and `DELETE`, behind HTTP Basic authentication over HTTPS. The app sends no other method (`COPY`, `LOCK`, `PROPPATCH` and `REPORT` are never used).

Tested so far against `rclone serve webdav` (in CI) and an in-process fake server. Nextcloud, ownCloud, Apache `mod_dav`, nginx `dav-ext` and Synology are covered by the `webdav-compat` spec; until then their behavior is not confirmed.

## Address and base path

- **Server URL.** Must start with `https://`, have a host, and hold no user name, password, `?` or `#`. The path is kept as typed, so you can paste what the server shows, such as `https://cloud.example.com/remote.php/dav/files/me`. A trailing `/` is added.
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
| rename | `PROPFIND` for the type, then `MOVE`, `Overwrite: F`, absolute `Destination` (trailing `/` for folders) |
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
| untrusted, expired or wrong-host certificate | not retried: check the URL |

The client does not retry by itself. The retry loop is in the sync engine. Repeating `list`, `stat`, `download` and `upload` is safe. After a lost reply a repeated `createFolder` can say "exists", and a repeated `rename` or `delete` can say "not found", because the first try may have worked. The sync engine must check with `stat` before it treats those as failures.

Time limits: 15 s to connect (including the TLS handshake), 60 s for the reply headers, 10 min for the reply to a `PUT` after the last byte, 60 s without a received byte during a download.

A server that closes the connection right after answering 413 or 507 hides that answer from the client (a limit of `dart:io`). The app then reports a broken connection after checking that the account and folder are fine. A server that keeps reading until the body is complete gives the "no space" message.

## Servers behind a reverse proxy

A proxy that changes the path in `href` answers, or the host in a `MOVE` `Destination`, breaks listing or renaming. A listing whose entries do not match the request is reported as an error and never as an empty folder. The "Test connection" step that fails shows which one.

## Tests

- `flutter test` runs the shared `RemoteStorage` contract against an in-process HTTPS server with fault switches (`test/fakes/fake_webdav_server.dart`).
- The server uses a test certificate authority in `test/fixtures/webdav/`. `tool/make_webdav_test_certs.py` regenerates it (needs the Python `cryptography` package). The keys are public test material.
- CI job `webdav-rclone` runs the contract, the connection test and the large-file memory tests (`RUN_LARGE=1`) against `rclone serve webdav`. To run it by hand, start `rclone serve webdav <dir> --addr 127.0.0.1:8443 --cert test/fixtures/webdav/server.pem --key test/fixtures/webdav/server.key --user test --pass <pw>` and set `WEBDAV_TEST_URL=https://127.0.0.1:8443/`, `WEBDAV_TEST_USER=test`, `WEBDAV_TEST_PASSWORD=<pw>`.
