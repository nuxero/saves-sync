# Tasks: webdav-compat

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (WC1 to WC8) refer to `requirements.md`; section numbers refer to `design.md`.

Record for each task whether it ran in the authoring sandbox ("Run here") or needs the GitHub Actions runner or a real server ("CI only", "Manual"), as the earlier WebDAV specs did. Docker is not available in the authoring sandbox (design 12, point 2), so every task that starts Apache, nginx or Nextcloud is CI only.

- [ ] 1. Server images and start script
  - `tool/webdav-servers/`: Dockerfiles and configurations for Apache and nginx, `nextcloud/IMAGE` and `setup.sh`, `start.sh` and `stop.sh` with the `rclone` case moved in from `ci.yml` (design 9). Pin the Debian base and the Nextcloud image by digest.
  - A temporary workflow step on the branch starts each server, runs `curl` `PROPFIND` against it, prints the version, and stops it. Confirm the Nextcloud start time and its `trusted_domains` port rule (design 8, 12 point 3).
  - _Requirements: WC1_

- [ ] 2. Capture tool and the confirmed answers
  - `tool/webdav_capture.dart` with the cases of design 6.1 (plus a `*.part` file name, design 12 point 4) and the redaction of 6.2.
  - Run it in the temporary step against all four servers; commit the captures under `test/fixtures/webdav/answers/<server>/`.
  - Replace every "guess" in design section 4 with what the capture shows. Write each difference into design section 13 with the decision: a fix (D2, the WC3.11 message, or a new one) or a table row. Take or drop D2 here.
  - _Requirements: WC3, WC7.1, WC7.2_

- [ ] 3. Parser test on the captures
  - `webdav_answers_test.dart`: secret scan of every saved file, then parse each `PROPFIND` answer and check the entries (design 6.3). Runs in `check`.
  - _Requirements: WC7.2, WC7.3_

- [ ] 4. Client fixes with fake-server switches
  - D3 destination check in `rename`, with the `ignoreOverwrite` switch. D4 slash-redirect comparison by segments, with `slashRedirectEncoding`. D2 and any other fix from task 2, each with its switch (design 5).
  - `webdav_compat_fake_test.dart`: one test per switch that fails without the fix. Check that the existing WebDAV, TLS and leak tests still pass unchanged, and update the request counts in tests that count `PROPFIND`s for `rename`.
  - _Requirements: WC3.2, WC3.3, WC3.5, WC3.11, WC8.1, WC8.3_

- [ ] 5. Server test, profiles and the cutting proxy
  - `test/fakes/cutting_proxy.dart` (design 8) with its own tests against the fake server: cut upstream, cut downstream, back-pressure, TLS passthrough.
  - `test/fakes/server_profiles.dart` filled from task 2 (design 7.2).
  - `webdav_server_test.dart` with the groups of design 7.3; delete `webdav_rclone_test.dart`. Make `webdav_large_test.dart` read the same variables, measure the time from the last body byte to the reply, and take the size per server (D9).
  - Add a fake-server test for WC3.9: an empty file and a 4 GiB + 1 upload carry `Content-Length` and no `Transfer-Encoding`.
  - Run the server test here against `rclone` 1.68.2 with `WEBDAV_RCLONE_BIN`, and against the fake server through the proxy.
  - _Requirements: WC2, WC3.8, WC3.9, WC3.10, WC4, WC5_

- [ ] 6. CI job `webdav-compat`
  - The matrix job of design 10 in `ci.yml`; remove `webdav-rclone` and the temporary step of task 1. Check that each entry passes and finishes in under 30 minutes; apply D9 to Nextcloud if needed.
  - Record in design section 13: the server versions, the `putReply` times, the large-file memory results, whether each server kept a partial file after a cut `PUT`, and the statuses seen (WC3.12, WC5.2).
  - _Requirements: WC1.2, WC1.6, WC5, WC7.4, WC8.4_

- [ ] 7. Documentation
  - `docs/webdav.md`: the compatibility table and the observations table (design 11.2), a section per server with the URL form and settings, the Nextcloud base paths, user ID and app passwords (WC3.8). Remove the "not confirmed" sentence.
  - `docs/manual-tests/webdav-compat.md` (design 11.3). Point section 1 of `docs/manual-tests/webdav-remote.md` to it.
  - README: the `webdav-compat` job, `tool/webdav-servers/`, the capture tool, and how to start a server locally.
  - _Requirements: WC6, WC8.6_

- [ ] 8. Final check on CI and by hand
  - `check`, every `webdav-compat` entry, `webdav-tls` and the other jobs pass. Fill design section 13 and the "Results" of the pull request.
  - Manual: run `docs/manual-tests/webdav-compat.md` against ownCloud and a Synology NAS if one is available, and fill their rows. Until then they stay "not checked yet" (WC6.2).
  - _Requirements: all_
