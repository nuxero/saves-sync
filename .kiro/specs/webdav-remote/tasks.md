# Tasks: webdav-remote

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (WD1 to WD15) refer to `requirements.md`; section numbers refer to `design.md`.

Nothing is built yet. When a task is done, change `[ ]` to `[x]` and add a line that says what ran where ("Run here" for the authoring sandbox, "CI only" for the `rclone` job), as in `secret-store`.

- [ ] 1. Endpoint rules and error type
  - `lib/domain/rules/webdav_endpoint.dart`: `parseWebDavEndpoint`, `WebDavEndpoint.urlFor`, `encodeSegment`, `decodeHref` (design 4). `AuthFailedReason` and `StorageAuthFailed.reason` in `storage_exception.dart` (design 2). Doc comments on `StorageAuthFailed` and `RemoteStorage.upload`.
  - Tests: every row of the endpoint table; a table of awkward names (space, `#`, `?`, `%`, `+`, `&`, `;`, quotes, accents, CJK, an emoji, trailing dot, a name of 255 bytes) through `urlFor` and back through `Uri.parse(...).pathSegments`; `decodeHref` for absolute URLs, lower-case hex, `%zz`, non-UTF-8 bytes, `+`; `StorageAuthFailed` default reason.
  - _Requirements: WD3, WD10.2_

- [ ] 2. Spike: early replies and abort in `dart:io`
  - A throwaway test against a minimal `HttpServer.bindSecure` on loopback (the start of `FakeWebDavServer`, with the certificate fixtures and `tool/make_webdav_test_certs.sh`). Check, with a 50 MiB `PUT`: (a) a server that answers 507 right after the headers: does `request.done` complete with the status while `addStream` is still going, and does `abort` stop the transfer; (b) a server that closes the socket mid-body: which exception arrives and from where; (c) a short stream with `contentLength` set: which exception; (d) `abort` during `openUrl`, during the body and during the reply; (e) `Stream.timeout` on a stalled response body closes the socket.
  - Write the results into design 8.1 and 11 point 1, and adjust the pipeline in task 4 to what was found. If (a) fails, use the fallback in 11 point 1 and say so in the design.
  - _Requirements: WD7.7, WD11.2_

- [ ] 3. Fake server and contract run for the simple paths
  - `test/fakes/fake_webdav_server.dart` with the in-memory tree and the switches of design 10.1 (add switches as the tests that need them are written). Make `remoteStorageContract` accept a `Future`-returning factory; check `storage_folder_remote_test.dart` and `fakes_test.dart` still pass.
  - _Requirements: WD1.3, WD14.1_

- [ ] 4. Request pipeline
  - `webdav_http.dart`: client setup, preemptive Basic, password cache and 401 reset, limits, redirect rule, cancel in each state, `readLimited`, `discard` (design 5). `webdav_errors.dart`: the table of design 7.1.
  - Tests: one per row of the table; each limit with a short injected value; cancel while connecting, sending, waiting and receiving, each within 1 second; no `Authorization` header after a redirect; the header is exactly `Basic base64(utf8("user:pass"))` for a non-ASCII password; `:` in the user name is refused.
  - _Requirements: WD2, WD4, WD9, WD10, WD11_

- [ ] 5. Listing, stat and Multi-Status parser
  - `webdav_xml.dart`, `list` and `stat` in `webdav_storage.dart` (design 6, 6.1).
  - Tests: saved answers per server style (Nextcloud, Apache, nginx dav-ext, rclone, Synology as written from docs), prefixes, default namespace, absolute and relative hrefs, `propstat` with `404`, no size, ISO date, hostile hrefs (`..`, `%2F`, `%00`), rewritten base path (error, not empty list), self entry missing, a file listed as a folder, DOCTYPE with an external entity, 10,000 entries in under 2 seconds, an answer over 64 MiB is refused, the slash redirect, `stat` of the root.
  - _Requirements: WD5_

- [ ] 6. Folders, rename and delete
  - `createFolder`, `rename`, `delete` (design 6), including the type check before `MOVE`, the `Destination` header, the 207 case and the 409-with-slash retry for `DELETE`.
  - Tests: statuses of WD6; the recorded requests show `Overwrite: F`, an absolute `Destination`, trailing slashes for collections only; 207 on `DELETE` fails; `rename` of a missing source sends no `MOVE`.
  - _Requirements: WD6_

- [ ] 7. Upload and download
  - `upload` with the length checks, early reply handling, cleanup `DELETE`, size check with `HEAD` fallback, progress (design 6.2, 8.1). `download` with the `StreamController` (design 8.3).
  - Tests: contract; wrong length both ways; 507 before the body is read; cancel during the body leaves no file on a server that keeps partial files; a dropped connection gives `StorageNetworkError` and no `DELETE`, and a second `upload` replaces the file (WD14.5); wrong size after `PUT`; no size reported (log line once); download cut short with and without `Content-Length`; cancel and pause reach the socket; progress rises and ends at `length`; `Accept-Encoding: identity` and no decompression of a `Content-Encoding: gzip` answer.
  - _Requirements: WD7, WD8, WD14.5_

- [ ] 8. Wiring and connection test
  - `webdav_services.dart` (`createWebDavStorage`); no provider. Run `testRemoteStorage` against the fake server, and again with a failing status on each step; check the first failing step and the cleanup.
  - Tests: invalid saved URL gives `StorageOtherError` with a fixed message; user name with `:`; `testRemoteStorage` passes and leaves nothing; a `403` on `MKCOL` shows `createFolder` with `forbidden`.
  - _Requirements: WD1.4, WD12_

- [ ] 9. Logging and leak test
  - One `webdav.request` warning per failed call, `webdav.list_skipped`, `webdav.size_unverified` (design 5.2, WD13). Leak test (design 10.3). A scan test for whole-body reads outside `readLimited` (design 8.2). Layer test passes.
  - _Requirements: WD4.5, WD8, WD13, WD14.6_

- [ ] 10. CI: rclone and large files
  - Job `webdav-rclone` in `ci.yml` (design 10.4). `webdav_rclone_test.dart`: contract and `testRemoteStorage`. `webdav_large_test.dart`: 2.5 GiB upload and download with the RSS check, and the `4 GiB + 1` discard run. Names with special characters on a real server.
  - CI only. The recipe is untested here (design 11 point 3). The first run may need changes.
  - _Requirements: WD14.2, WD14.4_

- [ ] 11. Documentation
  - `docs/webdav.md`, `docs/manual-tests/webdav-remote.md`, README (dependency `xml`, new files). Update the "implemented by" comments in `remote_storage.dart` and the `FakeRemoteStorage` doc if they name this spec as future work.
  - _Requirements: WD15_

- [ ] 12. Final check on CI and a real server
  - `check` and `webdav-rclone` pass. Run `docs/manual-tests/webdav-remote.md` on one real server (Nextcloud or Synology), with a wrong password, an untrusted certificate and a moved address. Record results in the pull request. Decide design 11 points 1, 4 and D5.
  - _Requirements: all_
