# Requirements: webdav-compat

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed specs `project-foundation` (`RemoteStorage`, `StorageException` family), `folder-access` (`testRemoteStorage`, `remoteStorageContract`), `webdav-remote` (`WebDavStorage`, `DavHttp`, the Multi-Status parser, `FakeWebDavServer`, the `webdav-rclone` CI job) and `webdav-tls` (`DavTrust`, plain HTTP confirmation, pinned certificates, the `webdav-tls` CI job) come first. Their requirement IDs are written "WD<n>.<m>" and "WT<n>.<m>".

## Scope

In scope: running the WebDAV test suites against more than one server implementation in CI (R10.7); a capture of what each server really answers; fixes in the WebDAV client for the differences that this finds; the open points that `webdav-remote` left for this spec (its design 6, 6.1, 7.1, 10.2 and 11 points 4 and 5); a compatibility table and manual test steps for the servers that cannot run in CI.

Out of scope: new features of the WebDAV remote beyond compatibility fixes (Nextcloud chunked upload, quota checks, `LOCK`, digest authentication, `Range` requests); a rule per server product chosen by detecting the product; push and pull orchestration and the retry loop (`snapshot-listing`, `push`, `pull`); any screen (`remotes-ui`); reverse proxies in CI.

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### WC1. Servers in CI

**User story:** As a user with a common WebDAV server, I want the app to be tested against servers like mine, not only against one.

1.1 CI SHALL run the WebDAV suites against four servers: `rclone serve webdav` (as today), Apache httpd 2.4 with `mod_dav` and `mod_dav_fs`, nginx with `ngx_http_dav_module` and the `dav-ext` module, and Nextcloud (design D1). (Traces to: 10.7)
1.2 EACH server version SHALL be pinned: the `rclone` release, a container image digest for the others. THE job SHALL print the server version, and the compatibility table (WC6) SHALL name it.
1.3 THE configuration of each server SHALL be checked in under `tool/webdav-servers/<server>/`, and one script SHALL start a server, wait until it answers, and export the test variables. THE same script SHALL work on a developer machine with Docker.
1.4 rclone, Apache and nginx SHALL serve HTTPS with the test certificate authority of `test/fixtures/webdav/`. Nextcloud SHALL serve plain HTTP and the tests SHALL use a confirmed plain HTTP trust for it (design D5).
1.5 EACH run SHALL use a random password, masked in the job log. No password or key that is not public test material SHALL be committed. (Traces to: 9.3)
1.6 WHEN the server of a matrix entry does not start or does not answer, THE entry SHALL fail. IT SHALL NOT skip.
1.7 THE server configurations SHALL use the server's defaults except where a default would make a normal setup fail (for example an upload size limit of 1 MiB or 1 GiB), and each changed setting SHALL be listed in the compatibility table with the reason, because a user must change it too.

### WC2. The same suites on every server

**User story:** As a developer, I want one set of tests that every server passes, so that a difference shows up as a failing test.

2.1 AGAINST every server of WC1.1, CI SHALL run: the shared `remoteStorageContract`; `testRemoteStorage` (passes and leaves nothing, or, on a server whose profile says it hides dot names, stops at the step of WC3.14 and leaves nothing); the awkward-names test of WD14.3 at every level of a path; the remote layout of R4.3 (WC3.10); a wrong password; the dropped-connection tests (WC4); and the large-file test (WC5). (Traces to: 10.7, 2.5)
2.2 THE tests SHALL live in one test file that reads the server from environment variables, so every server runs the same code. `test/adapters/webdav_rclone_test.dart` SHALL be replaced by it.
2.3 WHERE a server is known to differ in a way the client cannot hide (for example a name stored in another Unicode form), THE expectation SHALL come from one table of server profiles in the test code. Each entry SHALL give the reason, and the same reason SHALL be a row of the compatibility table. NO other test SHALL branch on the server.
2.4 THE client code in `lib/` SHALL NOT detect the server product (from `Server` headers, URL patterns or answers) to choose a behavior. A fix SHALL be a behavior that is correct for every server (design D6).
2.5 THE wrong-password test SHALL run last for each server, and the Nextcloud setup SHALL turn off brute-force protection, so that the delay it adds after failed logins does not slow or fail the other tests.

### WC3. Known differences

**User story:** As a user, I want the app to work with my server even when it answers a little differently from the others.

Each item names the behavior that the client SHALL have on every server. Design section 4 lists what each server is expected to answer, and task 2 confirms it.

3.1 `href` forms: THE client SHALL accept an `href` that is a path or an absolute URL, percent-encoded in upper or lower case, with any set of characters left unencoded (Nextcloud leaves `(`, `)`, `:` and `@` as they are), and with or without a trailing `/` on folders. THIS is already the rule of WD5.2 and WD5.3; this spec proves it with real answers. (Traces to: 2.3)
3.2 Names the server rewrites: WHEN a server stores a name in another Unicode form than the one sent (Nextcloud normalizes names to NFC), `stat` and `list` of that path SHALL still work, and `list` SHALL return the name as the server stores it. THE fix SHALL be decision D2, taken only if task 2 confirms the behavior. THE limit (a pulled file can get another Unicode form of its name) SHALL be in the compatibility table. (Traces to: 4.2) *Outcome: D2 was not needed; Nextcloud echoes the request path in `href`s (design 3.2).*
3.3 Slash redirects: THE redirect rule of WD9.2 SHALL compare the `Location` with the request by origin and by decoded path segments, not by the raw string, so a server that encodes the `Location` differently from the client is still recognized (decision D4). A `Location` with another origin SHALL stay an error.
3.4 `MKCOL` on an existing folder: `createFolder` SHALL keep checking first (WD6.1). A 405 SHALL stay `StorageAlreadyExists`. THE status that each server gives SHALL be in the capture (WC7) and the table.
3.5 `MOVE` onto an existing target: `rename` SHALL check the destination with `PROPFIND` `Depth: 0` before the `MOVE` and throw `StorageAlreadyExists` without a `MOVE` when it exists (decision D3), so a server that ignores `Overwrite: F` cannot replace a snapshot that exists before the check. A destination that another client creates between the `PROPFIND` and the `MOVE` can still be replaced on such a server; this spec accepts that window, as webdav-remote D9 does for `createFolder`, and does not use `LOCK`. THE compatibility table SHALL state the limit. A 412 SHALL stay `StorageAlreadyExists`. (Traces to: 4.7)
3.6 Collections without a trailing slash: `delete` SHALL work on a folder on every server, whether the server answers the `DELETE` without `/` with success, 409, or a slash redirect (WD6.3, webdav-remote design 6). THE capture SHALL record which one each server gives.
3.7 Missing `getcontentlength`: folders SHALL have a null size on every server. A file whose size is missing SHALL still pass the size check through `HEAD` (WD7.4). THE table SHALL say which servers report file sizes in `PROPFIND`.
3.8 Nextcloud base path: THE tests SHALL run with the server URL `…/remote.php/dav/files/<user>/` and, in one test, with the legacy `…/remote.php/webdav/`. `docs/webdav.md` SHALL explain both, that `<user>` is the user ID and not always the login name, and that an account with two-factor login needs an app password. (Traces to: 2.3)
3.9 Chunked uploads: THE client SHALL never send `Transfer-Encoding: chunked` (WD7.1), including for an empty file and for a file over 4 GiB. A test against the fake server SHALL check the request headers of both. THE capture SHALL record whether each server accepts a chunked `PUT`, for the table only.
3.10 The remote layout: ON every server, a folder named `.partial-<snapshot name>` with files in it SHALL be created, renamed to `<snapshot name>`, listed, and deleted, and the connection-test folder `.save-sync-test-<hex>` SHALL be accepted. (Traces to: 4.1, 4.3, 5.3)
3.11 Names a server refuses: WHEN a server refuses a file or folder name, THE error SHALL be a `StorageException` with a fixed message. IF task 2 shows a status that only means "name not allowed" on a server, THE message SHALL say so; otherwise the generic message of WD10.1 stays. *Outcome: Nextcloud answers 400 for `*.part`; a 400 to `PUT`, `MKCOL` or `MOVE` now gives the name message (design 13, F2).*
3.12 Transient statuses: THE list of transient statuses of WD10.3 SHALL change only if a CI server returns one of them for a permanent condition. THE design SHALL record the statuses seen in the runs. *Outcome: 500 stays transient; nginx's permanent 500 is handled by WC3.13.*
3.13 WHEN a server answers 500 to a `PUT`, THE client SHALL check the parent folder with one `PROPFIND` `Depth: 0` and SHALL throw `StorageNotFound` when it is missing, because nginx answers 500 for a `PUT` into a missing folder (design 13, F1). OTHERWISE the error SHALL stay `StorageNetworkError`.
3.14 WHEN a server leaves names that start with a dot out of folder listings, "Test connection" SHALL fail at a step of its own (`ConnectionStep.listShowsNew`) with a message that says so, because partial snapshots and dot files would be invisible to the sync engine (design 13, F3; nginx `dav-ext`). (Traces to: 2.5, 4.3, 5.8)

### WC4. Dropped connections on real servers

**User story:** As a user on bad Wi-Fi, I want a cut connection to end in an error that the app can retry, on any server.

4.1 A test proxy in `test/fakes/` SHALL forward TCP bytes between the client and a server and SHALL close both sides after a given number of bytes upstream (during a `PUT`) or downstream (during a `GET`). IT SHALL pass TLS through unchanged, SHALL count only the cuts it made (not other socket failures), and SHALL work for a server that is not on loopback: the client keeps the server's URL and only its connections go to the proxy.
4.2 THROUGH the proxy, on every server: a `PUT` cut after about half of a 32 MiB body SHALL throw `StorageNetworkError` within the limits of WD11.1; a second `upload` of the same path on a direct connection SHALL succeed and the size SHALL match.
4.3 A `GET` cut after half of the body SHALL end the stream with `StorageNetworkError` and SHALL never end as a complete file (WD8.3). THE test SHALL check that body bytes arrived and that the proxy made the cut, so a connection that fails earlier does not pass it.
4.4 WHETHER a server keeps a partial file after a cut `PUT` SHALL be recorded in the table, and SHALL NOT be asserted, because WD7.5 leaves the cleanup to the caller.

### WC5. Large files

5.1 THE large-file test of WD14.4 (2.5 GiB up and down, resident memory under 200 MiB above the start) SHALL run against every server of WC1.1, unless the Nextcloud entry exceeds its time budget; then Nextcloud SHALL run it with 1.1 GiB, which is above the 1 GiB defaults that matter (design D9). (Traces to: 10.1)
5.2 THE test SHALL measure, per server, the time from the last body byte of the largest `PUT` to the reply. THE design SHALL record it, and `DavLimits.putReply` (10 minutes) SHALL change only if a measured time is more than a quarter of it (webdav-remote design 11, point 4).

### WC6. Compatibility table and manual checks

**User story:** As a user, I want to know whether my server was tested and what I may have to change on it.

6.1 `docs/webdav.md` SHALL hold a compatibility table with one row per server of R10.7: name and version, tested in CI or by hand (with the date and app commit), the server URL form, settings the user must change, known differences and how the app handles them. (Traces to: 10.7)
6.2 ownCloud and Synology DSM SHALL be listed as "checked by hand", with the result "not checked yet" until someone runs the manual steps.
6.3 `docs/manual-tests/webdav-compat.md` SHALL describe how to run the server test file (WC2.2) and the capture tool (WC7) against a real server by setting environment variables, with the setup steps for ownCloud and Synology, and how to add the result to the table.
6.4 THE table SHALL also hold the per-server observations of WC3.4, WC3.6, WC3.7, WC3.9, WC4.4 and WC5.2.

### WC7. Captured answers

**User story:** As a developer, I want the parser tests to use what real servers send, so a parser change that breaks one fails in the normal test run.

7.1 A tool SHALL send a fixed list of raw requests (design 6) to a server and save the status, the headers that matter and the body of each answer under `test/fixtures/webdav/answers/<server>/`. IT SHALL use `dart:io` directly, not `WebDavStorage`, so it records the server and not the client.
7.2 THE saved answers SHALL have the origin, the path of the server URL (which can hold a user name) and the random folder names replaced by fixed placeholders, whatever percent-encoding the server uses. THEY SHALL hold no `Authorization` header and no password; a test SHALL check every saved file for both, for the password of the run when it is known, and for the CI host and ports. A capture into an existing folder SHALL remove a body file whose case did not answer 207 this time. (Traces to: 9.3)
7.3 A test in the `check` job SHALL parse every saved PROPFIND answer with `parseMultiStatus` and the self and child rules of `list` and `stat`, and SHALL check the expected entries. THIS replaces the hand-written answers that webdav-remote design 10.2 planned and did not write.
7.4 EACH matrix entry SHALL run the tool, upload the result as a job artifact, and print a diff against the saved answers. A difference SHALL NOT fail the job (a server update may change whitespace or dates), but a parse failure of the fresh answers in 7.3 SHALL.

### WC8. Rules for fixes, tests and CI

8.1 EVERY fix SHALL come with a switch in `FakeWebDavServer` that mimics the server's behavior and a test against it, so the fix is checked in the `check` job without the server.
8.2 `RemoteStorage` and its seven methods SHALL NOT change. A change to `testRemoteStorage` SHALL be listed in design section 13 with the server and the step that needed it (WD12.2).
8.3 THE requirements of `webdav-remote` and `webdav-tls` SHALL keep holding, including the leak test (WD13.3, WT6.3) and the trust rule for every connection (WT1).
8.4 THE CI job `webdav-compat` SHALL be a matrix over the four servers with `fail-fast: false`, and SHALL replace the `webdav-rclone` job. THE `webdav-tls` job SHALL stay as it is. EACH entry SHALL finish in under 30 minutes.
8.5 THE layer test, `flutter analyze --fatal-infos` and `dart format` SHALL pass.
8.6 THE README SHALL name the new job, the new files and how to start a server locally.
