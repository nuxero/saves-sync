# Requirements: webdav-tls

Source of truth: `docs/requirements.md` (referred to as "R<n>.<m>" below). The completed specs `project-foundation` (models, config file and its `schemaVersion` rule, `StorageException` family), `folder-access` (`testRemoteStorage`, `StorageFolderRemote`) and `webdav-remote` (`WebDavStorage`, `DavHttp`, `parseWebDavEndpoint`, `FakeWebDavServer`, the `webdav-rclone` CI job) come first. Requirement IDs of `webdav-remote` are written "WD<n>.<m>".

## Scope

In scope: `http://` server addresses behind a saved, per-remote confirmation (R2.6); certificates that the system does not trust, accepted only after the user trusts that exact certificate for that remote, and pinned by SHA-256 fingerprint (R2.8); what happens when a pinned server presents another certificate; the data that `remotes-ui` needs to show the warning and the trust prompt; the new persisted fields and the first `schemaVersion` bump with its migration; tests against the in-process server and `rclone serve webdav` with a self-signed certificate and over plain HTTP; documentation.

Out of scope: any screen or text shown in a dialog (`remotes-ui` shows the warning and the trust prompt); client certificates; a custom certificate authority store or importing a CA file; trusting a certificate for more than one remote at once; server-specific fixes (`webdav-compat`); the retry loop and building a remote from the saved configuration (`snapshot-listing`).

## Requirements

Each requirement uses EARS wording. "Traces to" names the source requirement in `docs/requirements.md`.

### WT1. One rule for every connection

**User story:** As a user, I want the trust decision I made to apply to everything the app sends to that server, not only to the first request.

1.1 THE trust rule of a remote (system trust, pinned certificate, or confirmed plain HTTP) SHALL be applied in one place: the `HttpClient` that `DavHttp` creates for that remote. Every request of a `WebDavStorage` SHALL go through that client, including streaming `PUT` and `GET`, the size check after `PUT`, the cleanup `DELETE`, the probe `PROPFIND` after a write error, and the repeat after a slash redirect. (Traces to: 2.8, 9.5)
1.2 THE rule SHALL be checked on every new TLS connection, including connections that the client opens after a pooled connection expired or the server closed one.
1.3 THE `clientFactory` test hook of WD2.3 SHALL only replace the system trust store, for tests that trust the test authority. IT SHALL NOT be able to turn the rule off: `DavHttp` SHALL set its own certificate callback after the factory returns, and SHALL NOT call the factory for a remote with a pinned certificate.
1.4 THE app SHALL expose no switch that accepts every certificate.

### WT2. Plain HTTP

**User story:** As a user with a server on my home network that only speaks `http://`, I want to use it after the app has told me that my password and saves travel unencrypted.

2.1 `parseWebDavEndpoint` SHALL accept `http://` URLs with the same rules as `https://` ones (host, no user info, no query, no fragment, path kept as typed). THE result SHALL say that the address is unencrypted (`WebDavEndpoint.isPlainHttp`), so the form can show the warning before the remote is saved. THE "Use an address that starts with https://" rejection of WD3.2 SHALL be removed. Other schemes SHALL still be rejected, with a message that names `https://` and `http://`. (Traces to: 2.6)
2.2 `WebDavRemote` SHALL gain a persisted confirmation: the origin (scheme, host and port) of the `http://` address that the user confirmed. THE confirmation SHALL count only while the remote's URL has that same origin. Changing the host, the port or the scheme SHALL drop it. (Traces to: 2.6)
2.3 WHEN the remote's URL is `http://` and it has no matching confirmation, `WebDavStorage` SHALL NOT open any connection to the server, and every operation SHALL throw `StorageTrustRequired` with problem `plainHttpNotConfirmed` (WT4). THIS SHALL hold whether the storage was built by `createWebDavStorage` or directly. (Traces to: 2.6, 9.3)
2.4 AS a second line of defense, `DavHttp` SHALL refuse to put an `Authorization` header on a request whose URL is `http://` unless it was created with plain HTTP allowed for that URL's origin. A test SHALL show that no byte reaches the server in that case.
2.5 WHEN a confirmed `http://` remote is used, THE client SHALL behave as for `https://` in every other way (WD4 to WD11), and SHALL send the same `Authorization` header. THE documentation SHALL say that anyone on the network path can read it. (Traces to: 2.6)
2.6 WHEN an `http://` server answers with a redirect to `https://` on the same host and path, THE call SHALL throw `StorageOtherError` with a message that asks the user to change the address to `https://`. THE request SHALL NOT be repeated (WD9). A redirect from `https://` to `http://` SHALL keep failing as WD9.2 says.
2.7 A remote with an `http://` URL SHALL ignore a pinned certificate (WT3), because no TLS is used.

### WT3. Certificates the system does not trust

**User story:** As a user with a home server that uses a self-signed certificate, I want to trust that one certificate for that one remote, and nothing else.

3.1 WHEN a TLS connection fails because the certificate is not trusted by the system (unknown or self-signed issuer, expired, or not for this host name), and the remote has no pinned certificate, THE call SHALL throw `StorageTrustRequired` with problem `certificateUntrusted` and the presented certificate's details (WT4.2). No request SHALL have been sent on that connection. (Traces to: 2.8)
3.2 THE certificate details SHALL be read from the server's leaf certificate, the one the callback of `dart:io` receives. THE fingerprint SHALL be the SHA-256 of its DER bytes.
3.3 `WebDavRemote` SHALL gain an optional pinned certificate: the origin it was trusted for, the SHA-256 fingerprint, and the subject, issuer and end of validity for display. THE pin SHALL count only while the remote's URL is `https://` with that origin; changing the host, the port or the scheme SHALL drop it. (Traces to: 2.8)
3.4 WHEN a remote has a pinned certificate, THE client SHALL accept a connection if and only if the leaf certificate's SHA-256 fingerprint equals the pin (decision D1). THE system trust store SHALL NOT be consulted, so a different certificate is rejected even when the system trusts it. THE host name and the validity dates SHALL NOT be checked for the pinned certificate (decision D2). (Traces to: 2.8)
3.5 WHEN a remote has a pinned certificate and the server presents another one, THE call SHALL throw `StorageTrustRequired` with problem `certificateChanged`, the presented certificate's details, and the pinned one's. THE client SHALL NOT replace the pin, and SHALL NOT fall back to system trust. Every following call SHALL fail the same way until the configuration changes. (Traces to: 2.8)
3.6 THE pin SHALL be set, replaced or removed only by a change to the saved `WebDavRemote`, which `remotes-ui` makes after the user confirms. THIS spec SHALL give pure functions for those changes (design 4.3).
3.7 A certificate failure that does not come with the presented certificate (for example a `CertificateException` raised without the callback) SHALL keep the WD10.4 mapping: `StorageOtherError`, not retried.
3.8 A TLS failure that is not about the certificate (protocol version, handshake reset) SHALL keep the WD10.3 mapping: `StorageNetworkError`. A trust problem SHALL never be retried.

### WT4. What the UI receives

**User story:** As the `remotes-ui` spec, I want one error type that tells me which question to ask the user, and everything I need to ask it.

4.1 `lib/platform/storage_exception.dart` SHALL gain one subclass, `StorageTrustRequired`, with a `problem` (`plainHttpNotConfirmed`, `certificateUntrusted`, `certificateChanged`), `presented` (the certificate the server showed, for the two certificate problems) and `pinned` (the saved pin, for `certificateChanged`). ITS `message` SHALL be fixed plain text with the action, like every `StorageException`. (Traces to: 10.4)
4.2 THE certificate details SHALL be a domain value (`CertificateInfo`) with: the SHA-256 fingerprint as 64 lower-case hex digits, the subject and issuer as `dart:io` gives them, the start and end of validity, and whether it is self-signed (subject equals issuer). A pure function SHALL format the fingerprint for display as 32 upper-case hex pairs separated by `:`.
4.3 `StorageTrustRequired` SHALL NOT be a `StorageNetworkError`, so `snapshot-listing` does not retry it.
4.4 `testRemoteStorage` SHALL report a trust problem at its first step with the `StorageTrustRequired` as the step's error, with no change to its code (WD12.1).

### WT5. Saved configuration

**User story:** As a user who updates the app, I want my remotes to keep working, and an older version of the app never to erase my trust decisions.

5.1 THE two new fields of `WebDavRemote` SHALL be optional in JSON, with "none" as the default. (Traces to: 11.4)
5.2 `JsonConfigRepository.currentSchemaVersion` SHALL become 2, and a migration from 1 to 2 SHALL add the defaults to every WebDAV remote, as project-foundation's rule requires. THE pre-migration file SHALL be kept as `config.json.v1.bak` (the existing mechanism).
5.3 THE migration table SHALL live in one file in `lib/data/`, and `JsonConfigRepository` SHALL use it by default, so `main.dart` and every later spec add their steps in one place.
5.4 THE migration SHALL work on the raw document and SHALL NOT throw on unexpected shapes (a remote that is not an object, a missing `remotes` list). It SHALL leave such parts unchanged, so the existing corrupt-file handling decides about them.
5.5 A version 2 file SHALL make a version 1 app refuse it with `ConfigTooNewException` (the existing rule). THE tests SHALL check this with a repository set to version 1.
5.6 NO password, `Authorization` header or private key SHALL be written to the config file. THE pin holds only public data. (Traces to: 9.3)

### WT6. Logging and secrets

6.1 THE password, the `Authorization` header and the user name SHALL NOT appear in any log entry, exception message or `cause`, over `http://` and over a pinned connection, as WD4.5 requires for `https://`. (Traces to: 9.3)
6.2 A trust failure SHALL be logged by the existing `webdav.request` warning (WD13.1), with one more field, `trust`, set to the problem name. NO log field SHALL hold the fingerprint, the subject, the issuer, a host or a URL.
6.3 THE leak test of WD13.3 SHALL also run against a plain HTTP server with a confirmed remote, against a pinned self-signed server, and through each of the three trust problems.

### WT7. Tests

7.1 THE test fixtures SHALL gain a self-signed certificate for `localhost` and `127.0.0.1`, a second self-signed certificate with the same subject and a new key (the "renewed" case), and an expired self-signed certificate. `tool/make_webdav_test_certs.py` SHALL write them and their SHA-256 fingerprints, so the Dart code is checked against a second implementation.
7.2 `FakeWebDavServer` SHALL be able to run over plain HTTP, to restart on the same port with another certificate while keeping its tree, and to count accepted connections.
7.3 AGAINST the in-process server, the tests SHALL cover: an untrusted self-signed certificate is rejected with the right fingerprint and subject and no request reaches the server; the same certificate pinned is accepted and the whole `remoteStorageContract` passes over it; a changed certificate is rejected as `certificateChanged`, both on the first connection and after a restart in the middle of a session (a new connection of a client that already worked); a pinned remote rejects a certificate that the test authority trusts; a pin for another origin is ignored; an expired pinned certificate is accepted; a cancel and a dropped connection still behave as in `webdav-remote` over a pinned connection; an `http://` remote without confirmation sends nothing and with confirmation passes the contract; the `http://` to `https://` redirect message.
7.4 IN CI, THE tests SHALL run against `rclone serve webdav` with a self-signed certificate (untrusted rejected, pinned accepted with the contract and `testRemoteStorage`, changed rejected after the test restarts `rclone` with the renewed certificate) and against `rclone serve webdav` over plain HTTP (with and without the confirmation).
7.5 THE migration tests SHALL cover: a version 1 file with WebDAV and storage folder remotes migrates, keeps every field and writes the `.v1.bak` copy; a version 2 file round-trips the new fields; a version 1 app refuses a version 2 file; odd shapes pass through the migration unchanged.
7.6 THE layer test, `flutter analyze --fatal-infos` and `dart format` SHALL pass.

### WT8. Documentation

8.1 `docs/webdav.md` SHALL describe plain HTTP and its risk, pinned certificates and what they protect against and what not, what happens when a certificate changes, and how a user can read a server's SHA-256 fingerprint to compare it with the one the app shows.
8.2 `docs/manual-tests/webdav-tls.md` SHALL describe checks against a real server with a self-signed certificate (Synology or Nextcloud on a home network), the certificate renewal case, and a plain HTTP server, on Linux and Android.
8.3 THE README SHALL name the new files. THE "https only" sentences in `docs/webdav.md` and in doc comments SHALL be updated.
