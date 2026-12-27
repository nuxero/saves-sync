# Tasks: webdav-remote

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (WD1 to WD15) refer to `requirements.md`; section numbers refer to `design.md`.

"Run here" means it ran in the authoring sandbox (Flutter 3.50.4, Dart 3.14.5, `rclone` 1.68.2 installed from its release zip, Python `cryptography` for the test certificates, no Docker, no emulator). "CI only" means it was written but needs the GitHub Actions runner.

- [x] 1. Endpoint rules and error type
  - `lib/domain/rules/webdav_endpoint.dart`: `parseWebDavEndpoint`, `WebDavEndpoint.urlFor`, `encodeSegment`, `decodeHref` (design 4). `AuthFailedReason` and `StorageAuthFailed.reason` in `storage_exception.dart` (design 2). Doc comments on `StorageAuthFailed` and `RemoteStorage.upload`.
  - Tests: every row of the endpoint table; a table of awkward names (space, `#`, `?`, `%`, `+`, `&`, `;`, quotes, accents, CJK, an emoji, trailing dot, a name of 255 bytes) through `urlFor` and back through `Uri.parse(...).pathSegments`; `decodeHref` for absolute URLs, lower-case hex, `%zz`, non-UTF-8 bytes, `+`; `StorageAuthFailed` default reason.
  - _Requirements: WD3, WD10.2_
  - Run here (19 tests in `test/domain/webdav_endpoint_test.dart`). `urlFor` takes a `List<String>`, not a `RelPath`, because `domain` cannot import `platform`.

- [x] 2. Spike: early replies and abort in `dart:io`
  - Done in the authoring sandbox with Dart 3.14.5 against a raw-socket server on plain HTTP (no `openssl` for TLS). Scripts in `spike/`, results in design 11 point 1, handling in design 8.1.
  - Findings: an early reply is visible only after the whole body is sent (and is lost when the server closes the socket, where `close()` hangs). `abort()` works in every state. A short stream gives `HttpException` from `close()`. `Stream.timeout` closes the socket.
  - Run here. Still to do when the fake server exists (task 3): repeat (a) to (e) over TLS in the fake server tests.
  - _Requirements: WD7.7, WD11.2_

- [x] 3. Fake server and contract run for the simple paths
  - `test/fakes/fake_webdav_server.dart` with the in-memory tree and the switches of design 10.1 (add switches as the tests that need them are written). Make `remoteStorageContract` accept a `Future`-returning factory; check `storage_folder_remote_test.dart` and `fakes_test.dart` still pass.
  - _Requirements: WD1.3, WD14.1_
  - Run here. Certificates made by `tool/make_webdav_test_certs.py` (Python, not `openssl.sh`). The spike cases (a) to (e) were repeated over TLS in `webdav_transfer_test.dart` and `webdav_http_test.dart`; they behave as in the plain-HTTP spike.

- [x] 4. Request pipeline
  - `webdav_http.dart`: client setup, preemptive Basic, password cache and 401 reset, limits, redirect rule, cancel in each state, `readLimited`, `discard` (design 5). `webdav_errors.dart`: the table of design 7.1.
  - Tests: one per row of the table; each limit with a short injected value; cancel while connecting, sending, waiting and receiving, each within 1 second; no `Authorization` header after a redirect; the header is exactly `Basic base64(utf8("user:pass"))` for a non-ASCII password; `:` in the user name is refused.
  - _Requirements: WD2, WD4, WD9, WD10, WD11_
  - Run here (`webdav_http_test.dart`, `webdav_ops_test.dart`: 24 and 94 tests, with one test per row of the status table). The connect limit had to cover the TLS handshake (design 5.3). The connect timeout, the cancel while connecting and the handshake stall use a listening socket that never answers.

- [x] 5. Listing, stat and Multi-Status parser
  - `webdav_xml.dart`, `list` and `stat` in `webdav_storage.dart` (design 6, 6.1).
  - Tests: saved answers per server style (Nextcloud, Apache, nginx dav-ext, rclone, Synology as written from docs), prefixes, default namespace, absolute and relative hrefs, `propstat` with `404`, no size, ISO date, hostile hrefs (`..`, `%2F`, `%00`), rewritten base path (error, not empty list), self entry missing, a file listed as a folder, DOCTYPE with an external entity, 10,000 entries in under 2 seconds, an answer over 64 MiB is refused, the slash redirect, `stat` of the root.
  - _Requirements: WD5_
  - Run here (28 tests in `webdav_list_test.dart`, including 10,000 entries and an answer over 64 MiB). The saved answers per server product were not written as files: the fake server writes the three namespace styles, absolute hrefs, lower-case hex and split `propstat`; real captures wait for `webdav-compat`.

- [x] 6. Folders, rename and delete
  - `createFolder`, `rename`, `delete` (design 6), including the type check before `MOVE`, the `Destination` header, the 207 case and the 409-with-slash retry for `DELETE`.
  - Tests: statuses of WD6; the recorded requests show `Overwrite: F`, an absolute `Destination`, trailing slashes for collections only; 207 on `DELETE` fails; `rename` of a missing source sends no `MOVE`.
  - _Requirements: WD6_
  - Run here (in `webdav_ops_test.dart`).

- [x] 7. Upload and download
  - `upload` with the length checks, early reply handling, cleanup `DELETE`, size check with `HEAD` fallback, progress (design 6.2, 8.1). `download` with the `StreamController` (design 8.3).
  - Tests: contract; wrong length both ways; 507 with the server reading on, and 507 with the server closing (network error after a parent `PROPFIND`, design 8.1); cancel during the body leaves no file on a server that keeps partial files; a dropped connection gives `StorageNetworkError` and no `DELETE`, and a second `upload` replaces the file (WD14.5); wrong size after `PUT`; no size reported (log line once); download cut short with and without `Content-Length`; cancel and pause reach the socket; progress rises and ends at `length`; `Accept-Encoding: identity` and no decompression of a `Content-Encoding: gzip` answer.
  - _Requirements: WD7, WD8, WD14.5_
  - Run here (20 tests in `webdav_transfer_test.dart`, run four times in a row without a failure). A fake server that stores a partial file after an abort made the cleanup test racy until the fake finished the aborted `PUT` before it handled the `DELETE`.

- [x] 8. Wiring and connection test
  - `webdav_services.dart` (`createWebDavStorage`); no provider. Run `testRemoteStorage` against the fake server, and again with a failing status on each step; check the first failing step and the cleanup.
  - Tests: invalid saved URL gives `StorageOtherError` with a fixed message; user name with `:`; `testRemoteStorage` passes and leaves nothing; a `403` on `MKCOL` shows `createFolder` with `forbidden`.
  - _Requirements: WD1.4, WD12_
  - Run here (`webdav_connection_test.dart`, 18 tests).

- [x] 9. Logging and leak test
  - One `webdav.request` warning per failed call, `webdav.list_skipped`, `webdav.size_unverified` (design 5.2, WD13). Leak test (design 10.3). A scan test for whole-body reads outside `readLimited` (design 8.2). Layer test passes.
  - _Requirements: WD4.5, WD8, WD13, WD14.6_
  - Run here. Checked by a mutation: adding the user name to the log fields made the leak test fail.

- [x] 10. CI: rclone and large files
  - Job `webdav-rclone` in `ci.yml` (design 10.4). `webdav_rclone_test.dart`: contract and `testRemoteStorage`. `webdav_large_test.dart`: 2.5 GiB upload and download with the RSS check, and the `4 GiB + 1` discard run. Names with special characters on a real server.
  - CI only. The recipe is untested here (design 11 point 3). The first run may need changes.
  - _Requirements: WD14.2, WD14.4_
  - `webdav_rclone_test.dart` and `webdav_large_test.dart` ran here against `rclone` 1.68.2 started with the job's flags: 24 tests pass, 2.5 GiB peak memory growth 23 MiB up and 14 MiB down, 4 GiB + 1 in 6 minutes total. The rclone run found that `MKCOL` on an existing folder answers 201 (design D9). The Actions job `webdav-rclone` is in `ci.yml` and its YAML parses, but it has not run on GitHub.

- [x] 11. Documentation
  - `docs/webdav.md`, `docs/manual-tests/webdav-remote.md`, README (dependency `xml`, new files). Update the "implemented by" comments in `remote_storage.dart` and the `FakeRemoteStorage` doc if they name this spec as future work.
  - _Requirements: WD15_
  - `docs/webdav.md`, `docs/manual-tests/webdav-remote.md` and the README are written.

- [ ] 12. Final check on CI and a real server
  - `check` and `webdav-rclone` pass. Run `docs/manual-tests/webdav-remote.md` on one real server (Nextcloud or Synology), with a wrong password, an untrusted certificate and a moved address. Record results in the pull request. Decide design 11 points 1, 4 and D5.
  - _Requirements: all_
  - Open. Needs the GitHub Actions run of `check` and `webdav-rclone`, and a real server. Design 11 point 1 is settled by the spike; points 4 and D5 wait for the real-server run.
