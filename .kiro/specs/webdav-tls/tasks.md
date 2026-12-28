# Tasks: webdav-tls

Order matters: each task builds on the previous ones and leaves `dart format --set-exit-if-changed .`, `flutter analyze --fatal-infos` and `flutter test` green. Requirement IDs (WT1 to WT8) refer to `requirements.md`; section numbers refer to `design.md`.

Record for each task whether it ran in the authoring sandbox ("Run here") or needs the GitHub Actions runner or a device ("CI only", "Manual"), as `webdav-remote` did.

- [ ] 1. Spike: `badCertificateCallback` in `dart:io`
  - A script in `.kiro/specs/webdav-tls/spike/` against `HttpServer.bindSecure` on loopback with the existing fixtures and a self-signed certificate. Answer points (a) to (g) of design 11.1 and write the results there.
  - If the callback does not receive the leaf, switch the design to `connectionFactory` (D1, third option) before task 5.
  - _Requirements: WT1.2, WT3.2, WT3.4_

- [ ] 2. Fixtures and certificate values
  - `tool/make_webdav_test_certs.py`: `self_signed`, `self_signed_renewed`, `self_signed_expired` and a `.sha256` file per fixture, with `--only self_signed` so the existing files stay as they are (design 9.1).
  - `lib/domain/models/certificate.dart`: `CertificateInfo`, `CertificatePin` with JSON, `formatFingerprint` (design 4.2). `certificateInfoOf` in `lib/adapters/webdav_trust.dart` with `DartSha256().hashSync` (D5).
  - Tests: `certificate_test.dart`, every fixture against its `.sha256`.
  - _Requirements: WT4.2, WT7.1_

- [ ] 3. Endpoint rules and the remote model
  - `parseWebDavEndpoint` accepts `http://`, `isPlainHttp`, `origin`, `webDavOrigin` (design 4.1). `WebDavRemote` fields, getters, `confirmPlainHttp`, `trustCertificate`, `withoutTrustedCertificate`, `copyWith(url:)` dropping stale fields (design 4.3).
  - `StorageTrustRequired` and `TrustProblem` in `storage_exception.dart` (design 2). Update the doc comment of the sealed class to list the new subclass.
  - Tests: endpoint table rows of 4.1, origin cases, model rows of 9.3. The layer test passes with `platform` importing `domain/models/certificate.dart`.
  - _Requirements: WT2.1, WT2.2, WT3.3, WT3.6, WT4.1, WT4.3_

- [ ] 4. Config schema version 2
  - `lib/data/config_migrations.dart` with `migrateV1ToV2`; `currentSchemaVersion = 2`; `migrations` defaults to `configMigrations`; the parse after a migration goes through the corrupt-file handling (design 7).
  - Tests: the migration rows of 9.3; the existing repository tests still pass; `main.dart` loads a version 1 file.
  - _Requirements: WT5_

- [ ] 5. Trust in the request pipeline
  - `DavTrust`, `createDavClient` with the callback (design 5.1, 5.2). `DavHttp` and `WebDavStorage` take `trust:` (default system). Plain HTTP guard before the password read (5.3). Mapping of a rejected certificate (5.4). `http://` to `https://` redirect message (5.5). `createWebDavStorage` builds the trust with `DavTrust.forRemote`.
  - Fake server: `plainHttp`, `restart(cert:)`; `DavHarness.make(trust:)` (design 9.2).
  - Tests: every row of 9.3 for `webdav_tls_test.dart` and `webdav_plain_http_test.dart`; change the three certificate tests in `webdav_http_test.dart` to expect `certificateUntrusted` with details.
  - _Requirements: WT1, WT2.3 to WT2.7, WT3, WT4.4_

- [ ] 6. Logging and leak test
  - `trust` field on the `webdav.request` warning (design 8). Extend `webdav_leak_test.dart` to plain HTTP, a pinned connection and the three problems; check no log field holds the fingerprint, subject or issuer.
  - _Requirements: WT6_

- [ ] 7. CI: `rclone` with a self-signed certificate and over plain HTTP
  - `webdav_tls_rclone_test.dart`, starting and restarting `rclone` itself; job `webdav-tls` in `ci.yml` (design 9.4). Run it locally first with `WEBDAV_RCLONE_BIN` pointing at `rclone` 1.68.2.
  - _Requirements: WT7.4_

- [ ] 8. Documentation
  - `docs/webdav.md`: plain HTTP and its risk, pinned certificates, what changes when a certificate changes, how to read a fingerprint, section 10 of the design in user terms; remove the "https only" sentences. `docs/manual-tests/webdav-tls.md` (Linux and Android). README: new files and the `webdav-tls` CI job. Doc comments in `webdav_endpoint.dart` and `webdav_http.dart` that say https only.
  - _Requirements: WT8_

- [ ] 9. Final check on CI and a real server
  - `check`, `webdav-rclone` and `webdav-tls` pass. Run `docs/manual-tests/webdav-tls.md` on one real server with a self-signed certificate, including a renewal, and on Android. Record results in the pull request. Decide D2 (expired pins) with the owner.
  - _Requirements: all_
