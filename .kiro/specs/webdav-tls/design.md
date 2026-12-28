# Design: webdav-tls

Section numbers here are referred to by `tasks.md`. Requirement IDs (WT1 to WT8) refer to `requirements.md`; "WD<n>" and "design of webdav-remote" refer to the `webdav-remote` spec.

## 1. Project layout

```
lib/
  domain/
    models/certificate.dart              # NEW: CertificateInfo, CertificatePin, formatFingerprint (section 4.2)
    models/remote.dart                   # + plainHttpConfirmedFor, trustedCertificate, trust helpers (4.3)
    rules/webdav_endpoint.dart           # http:// accepted, isPlainHttp, origin, webDavOrigin() (4.1)
  platform/
    storage_exception.dart               # + TrustProblem, StorageTrustRequired (section 2)
  data/
    config_migrations.dart               # NEW: the migration table, 1 -> 2 (section 7)
    json_config_repository.dart          # currentSchemaVersion = 2, default migrations, guarded parse after migration
  adapters/
    webdav_trust.dart                    # NEW: DavTrust, client creation, certificate callback, certificateInfoOf (section 5)
    webdav_http.dart                     # uses DavTrust; plain-HTTP guard; trust error mapping (5.3, 5.4)
    webdav_errors.dart                   # http -> https redirect message (5.5)
    webdav_services.dart                 # builds DavTrust from the WebDavRemote (5.1)
test/
  fixtures/webdav/self_signed*.pem|.key|.sha256   # NEW (section 9.1)
  fakes/fake_webdav_server.dart          # + plainHttp, restart(cert:), (section 9.2)
  adapters/webdav_tls_test.dart          # NEW: trust rules against the fake server
  adapters/webdav_plain_http_test.dart   # NEW
  adapters/webdav_tls_rclone_test.dart   # NEW: runs only when WEBDAV_RCLONE_BIN is set (CI job webdav-tls)
  data/config_migrations_test.dart       # NEW
  domain/certificate_test.dart           # NEW
  adapters/webdav_certificate_info_test.dart   # NEW: certificateInfoOf against the Python fingerprints
tool/make_webdav_test_certs.py           # + self-signed fixtures and fingerprints
spike/                                   # under .kiro/specs/webdav-tls/, section 11 point 1
docs/webdav.md, docs/manual-tests/webdav-tls.md
```

No new layer and no new package dependency (section 3.5).

## 2. Interface change

```dart
// lib/platform/storage_exception.dart
enum TrustProblem {
  plainHttpNotConfirmed,  // http:// remote without a matching confirmation. Nothing was sent.
  certificateUntrusted,   // the system does not trust the certificate, and there is no pin
  certificateChanged,     // a pin exists and the server showed another certificate
}

/// The user must decide whether to trust this server. Never retried.
final class StorageTrustRequired extends StorageException {
  final TrustProblem problem;
  final CertificateInfo? presented;  // set for the two certificate problems
  final CertificatePin? pinned;      // set for certificateChanged
  const StorageTrustRequired(super.message, {required this.problem, this.presented, this.pinned, super.cause});
}
```

`StorageException` is sealed, so a new subclass is a breaking change for an exhaustive `switch`. No such `switch` exists yet (checked with `grep`; only `on StorageException catch` clauses), and the sync engine and UI specs that will switch on it come later. A new subclass was chosen over a `reason` on `StorageOtherError`, because the UI needs a different flow (a question with certificate details) and `snapshot-listing` must be able to tell "do not retry, ask the user" by type.

`platform` imports `domain/models/certificate.dart`, which the layer rule allows (platform may use domain). `CertificateInfo` is a domain value because `CertificatePin` in the saved `WebDavRemote` is built from it.

`toString()` stays `'$runtimeType: $message'`. The subject and issuer can hold a host name, so they are only in fields, never in `message` or `toString()` (WT6.1).

Messages (fixed text):

| Problem | Message |
|---|---|
| `plainHttpNotConfirmed` | "This remote uses http://, so the password and saves would travel unencrypted. Open the remote and confirm, or change the address to https://." |
| `certificateUntrusted` | "This device does not trust the server's certificate. Open the remote to check the certificate, and trust it only if it is your server's." |
| `certificateChanged` | "The server's certificate changed since you trusted it. Open the remote and compare the new certificate before you trust it." |

## 3. Choices

### 3.1 Decision D1: strict pin, checked by the certificate callback with no system roots

The prompt says "accept only that certificate". Three ways to do that with `dart:io`:

| Option | How | Problem |
|---|---|---|
| Pin as an exception only | Default `SecurityContext`; `badCertificateCallback` accepts the pinned fingerprint | The callback runs only when system validation fails. A certificate that the system trusts would be accepted for a pinned remote, which is not "only that certificate". |
| Check after connecting | Read `HttpClientResponse.certificate` | The request, with its `Authorization` header, has already been sent. Ruled out. |
| Own TLS connection | `HttpClient.connectionFactory` with `SecureSocket.startConnect`, then compare `peerCertificate` | Works, but bypasses the proxy handling of `HttpClient`, and is more code to own. |
| **No system roots** | **`HttpClient(context: SecurityContext(withTrustedRoots: false))`. No certificate passes validation, so the callback runs on every handshake and decides alone** | **None found. Spike to confirm (section 11, point 1).** |

For a remote without a pin the default context is used, and the callback only records the presented certificate and returns `false` (section 5.2).

A consequence that `remotes-ui` must handle: when a user moves a pinned server to a publicly trusted certificate (for example Let's Encrypt), the app reports `certificateChanged`. The UI offers "trust the new certificate" and "stop trusting a saved certificate" (`withoutTrustedCertificate`, section 4.3). After the second, system trust applies again, and a self-signed certificate would give `certificateUntrusted` with its details. The flow ends in a valid state either way, without the client probing the system store.

### 3.2 Decision D2: a pinned certificate ignores host name and dates

Home servers are often reached by IP address while their self-signed certificate names something else (`CN=synology`), and self-signed certificates expire without anyone renewing them. The fingerprint is the identity the user checked. So for a pinned remote the callback compares only the fingerprint (and that the connection goes to the pin's host and port, section 5.2).

What this gives up: expiry limits the damage of a stolen key, and a pinned expired certificate keeps working. `CertificateInfo.notAfter` is saved in the pin so `remotes-ui` can show "expired" next to it. **Open for the owner**: say if an expired pinned certificate should be refused instead (one line in the callback).

### 3.3 Decision D3: fingerprint of the whole certificate, not of the public key

Pinning the public key (SPKI) would survive a renewal that keeps the key. `dart:io` gives the DER bytes but no parsed fields, so SPKI pinning needs an ASN.1 parser (a new package, or code to own). Most self-signed renewals (Synology, Nextcloud's snakeoil, `mkcert`) make a new key anyway. The whole-certificate fingerprint is also what browsers and `openssl x509 -fingerprint -sha256` show, so the user can compare it. Renewal therefore gives `certificateChanged` and a new prompt (WT3.5).

### 3.4 Decision D4: confirmations are bound to the origin

Both new fields store the origin (`scheme://host:port`, host in lower case, port always written) they were given for. They count only while the remote's URL has that origin, and `copyWith(url: …)` keeps them only when the old and the new address have the same origin and it is the one they were given for, so an edit never makes a stale field (one for another origin, from a hand-edited file) active. So editing the address of a confirmed `http://` remote to another host asks again, and a pin never follows the remote to another server. Changing only the path or the base path keeps them: same server.

### 3.5 Decision D5: SHA-256 from the existing `cryptography` package

The callback of `dart:io` is synchronous, so the hash must be too. `cryptography` (already a direct dependency of `secret-store`) has `DartSha256().hashSync(der)`, a pure Dart implementation. `package:crypto` (`sha256.convert`) is in the lock file only as a transitive dependency; using it would add a direct dependency. If `hashSync` turns out to be missing or awkward, `crypto` is the fallback and the README lists it. Cost: one hash of about 1 KiB per handshake.

### 3.6 Decision D6: any certificate failure can be trusted

The callback does not say why validation failed (unknown issuer, expired, wrong host name). The app could guess (self-signed when subject equals issuer, expired from the dates), but cannot tell a host name mismatch without parsing the subject alternative names. So every certificate failure becomes `certificateUntrusted` with the details, and `remotes-ui` words the prompt from `selfSigned`, `notAfter` and `issuer`. R2.8 holds: the user trusts that exact certificate for that remote. A narrower rule (offer trust only for self-signed) would lock out a common setup: a private CA such as Caddy's internal CA or `step-ca`, whose leaf is not self-signed.

## 4. Domain

### 4.1 Endpoint rules (`webdav_endpoint.dart`)

Changes to `parseWebDavEndpoint`:

| Input | Before | After |
|---|---|---|
| `http://nas.local:5005/dav` | invalid ("Use an address that starts with https://.") | valid, `isPlainHttp = true` |
| `ftp://host/`, `dav://host/` | "The address must start with https://." | "The address must start with https:// or http://." |
| `nas.local` (no scheme) | "The address must start with https://, for example …" | same, naming both schemes |
| everything else | unchanged | unchanged |

`WebDavEndpoint` gains `bool get isPlainHttp` and `String get origin`. `root` keeps the scheme (it was always `https`; `urlFor` already uses `root.scheme`). `toString()` stays without the scheme-less authority it has today.

```dart
/// `scheme://host:port`, lower-case scheme and host, default port written out,
/// IPv6 in brackets. Null when the URL does not parse.
String? webDavOrigin(String url);
```

### 4.2 Certificates (`models/certificate.dart`)

```dart
@immutable
final class CertificateInfo {
  final String sha256;       // 64 lower-case hex digits of SHA-256(DER)
  final String subject;      // as dart:io gives it, for example "/CN=synology"
  final String issuer;
  final DateTime notBefore;  // UTC
  final DateTime notAfter;   // UTC
  bool get selfSigned => subject == issuer;
  bool isExpiredAt(DateTime now);
}

@immutable
final class CertificatePin {
  final String origin;       // see 4.1
  final String sha256;
  final String subject, issuer;
  final DateTime notAfter;
  Map<String, Object?> toJson(); factory CertificatePin.fromJson(Map<String, Object?>);
}

/// "AB:CD:…", 32 pairs. Throws ArgumentError when [sha256] is not 64 hex digits.
String formatFingerprint(String sha256);
```

`CertificatePin.fromJson` throws `FormatException` when `sha256` is not 64 lower-case hex digits, like every other malformed field (the existing corrupt-file handling then applies).

### 4.3 `WebDavRemote`

New fields and helpers:

```dart
final String? plainHttpConfirmedFor;        // origin of the confirmed http:// URL
final CertificatePin? trustedCertificate;

bool get plainHttpConfirmed;                // url is http:// and origin == plainHttpConfirmedFor
CertificatePin? get activePin;              // url is https:// and origin == trustedCertificate.origin, else null

WebDavRemote confirmPlainHttp();            // sets plainHttpConfirmedFor = origin of url; no-op for https
WebDavRemote trustCertificate(CertificateInfo presented);   // pin for the current origin; throws for http://
WebDavRemote withoutTrustedCertificate();
WebDavRemote copyWith({..., String? url});  // drops both fields when the origin of the new url differs
```

`==`, `hashCode` and `toJson` include the new fields. JSON keys: `plainHttpConfirmedFor` (string or null) and `trustedCertificate` (object or null). Example:

```json
{ "id": "r1", "type": "webdav", "name": "NAS", "url": "https://192.168.1.10:5006/",
  "basePath": "Saves", "username": "me", "plainHttpConfirmedFor": null,
  "trustedCertificate": { "origin": "https://192.168.1.10:5006",
    "sha256": "3f…(64 hex)", "subject": "/CN=synology", "issuer": "/CN=synology",
    "notAfter": "2027-03-01T00:00:00.000Z" } }
```

Only public data is saved (WT5.6). The existing "no `password` key in the file" test covers the new fields too.

## 5. Request pipeline

### 5.1 `DavTrust` (`webdav_trust.dart`)

```dart
final class DavTrust {
  const DavTrust.system();                       // https, system roots
  const DavTrust.pinned(CertificatePin pin);     // https, only this certificate
  const DavTrust.plainHttp(String origin);       // confirmed http://, for this origin only
  static DavTrust forRemote(WebDavRemote r, WebDavEndpoint e);
}
```

`forRemote`: `http://` and `plainHttpConfirmed` gives `plainHttp(endpoint.origin)`; `http://` without it gives `system`, which the guard of 5.3 refuses; `https://` with `activePin` gives `pinned`; otherwise `system`. `createWebDavStorage` calls it and passes the result to `WebDavStorage`, which passes it to `DavHttp`. The default of the `WebDavStorage` and `DavHttp` constructors is `DavTrust.system()`, so the existing tests keep working.

### 5.2 Client and callback

```dart
HttpClient createDavClient(DavTrust trust, HttpClient Function()? clientFactory, void Function(CertificateInfo) onRejected) {
  final HttpClient c = switch (trust) {
    pinned => HttpClient(context: SecurityContext(withTrustedRoots: false)),   // factory not used (WT1.3)
    _      => (clientFactory ?? HttpClient.new)(),
  };
  c.badCertificateCallback = (X509Certificate cert, String host, int port) {
    final CertificateInfo info = certificateInfoOf(cert);
    if (trust is pinned && info.sha256 == pin.sha256 && '$host:$port' matches pin.origin) return true;
    onRejected(info);
    return false;
  };
  return c;
}
```

The callback is set after the factory returns, so a factory cannot install its own (WT1.3). It is the only place that decides about a certificate. `DavHttp` keeps exactly one client, so every request of WD and every new connection of the pool goes through it (WT1.1, WT1.2).

Which certificate the callback receives: on Linux and Android, `dart:io` calls the callback from BoringSSL's verify callback with `X509_STORE_CTX_get0_cert`, which is the leaf being verified, not the certificate in the chain where verification failed (`runtime/bin/security_context.cc`, `SSLCertContext::CertificateCallback`). The verify callback can run more than once per handshake (once per error), so the callback must give the same answer each time; it does, because it depends only on the certificate. The spike (section 11, point 1) confirms both on Dart 3.14.

`certificateInfoOf(X509Certificate)` hashes `cert.der` (D5) and copies `subject`, `issuer`, `startValidity` and `endValidity` (as UTC).

### 5.3 Plain HTTP guard

In `DavHttp.send`, after the cancel check and before the password is read:

```
if (url.scheme == 'http' && !(trust is plainHttp && origin(url) == trust.origin)) throw StorageTrustRequired(plainHttpNotConfirmed)
```

The check is on the request URL, not only on the endpoint, so a URL built anywhere else is covered too. The trust value carries the confirmed origin, so code that builds a `WebDavStorage` directly cannot pair a confirmation with another server (review of PR #15). Since it comes before `openUrl`, no connection is opened (WT2.3, WT2.4). It is logged like any failed call (section 8).

### 5.4 Mapping a rejected certificate

`DavHttp` keeps `CertificateInfo? _rejected`, set by `onRejected`. In the `catch` of `send`, before `mapTransportError`:

```
if (e is HandshakeException && _rejected != null && text mentions CERTIFICATE_VERIFY_FAILED or certificate) {
  final info = _rejected;   // not cleared, see below
  throw StorageTrustRequired(trust is pinned ? certificateChanged : certificateUntrusted,
                             presented: info, pinned: trust is pinned ? pin : null)
}
```

A certificate failure without a recorded certificate keeps the WD10.4 mapping (WT3.7). Any other TLS failure keeps WD10.3 (WT3.8).

The slot is per client, not per connection, because `badCertificateCallback` gets no request. With up to 4 connections opening at once, a failed handshake could report the certificate that another connection to the same host and port saw. Both came from the same server address within the same moment, so the details shown are still that server's. Listed as risk 3.

The slot is never cleared. A first version cleared it on use, so two rejections that overlapped before their errors were handled would leave the second call with no details (a plain certificate `StorageOtherError` and no trust prompt; found in the review of PR #15). Not clearing is safe: a `CERTIFICATE_VERIFY_FAILED` failure always comes after the callback wrote the slot for that handshake, so the slot holds the newest rejected certificate. On loopback the race could not be made to happen (24 parallel calls handled each error before the next callback), so the parallel tests in `webdav_tls_test.dart` guard the property but do not prove the old code wrong.

Download errors arrive through the stream (WD8.2), so a trust problem on `download` is an error event of the returned stream, as every other error is.

### 5.5 Redirects

WD9 already refuses every redirect except "same URL plus `/`". One message is added in `webdav_errors.dart`: when the request was `http://` and `Location` resolves to `https://` on the same host (any port) and the same path, the message is "The server only accepts https://. Change the address of the remote to https://." The request is not repeated: the password would have gone over `http://` already, and switching the scheme silently would hide that from the user.

## 6. When the certificate changes

| Saved state | Server shows | Result |
|---|---|---|
| no pin | certificate the system trusts | works (unchanged) |
| no pin | certificate the system does not trust | `certificateUntrusted`, presented = that certificate |
| pin A | A | works, on every connection, whatever the host name and dates |
| pin A | B, self-signed (renewed) | `certificateChanged`, presented = B, pinned = A |
| pin A | B, trusted by the system (moved to a public CA) | `certificateChanged` (D1); after "stop trusting", system trust works |
| pin A for `https://nas:5006` | URL edited to `https://nas2:5006` | pin dropped by `copyWith` (D4); system trust applies |
| pin A | URL edited to `http://…` | pin dropped; the `http://` confirmation is asked for |
| pin A, during a push | server restarts with B, next connection | that call fails with `certificateChanged`; `push` fails and deletes the partial snapshot as for any error (R4.9), which also fails with `certificateChanged`, and the partial snapshot stays until the next push or the cleanup of R7.4 |

The client never changes the pin by itself, and the error is the same on every following call until the saved remote changes (WT3.5).

When the certificate changes while a client has pooled connections, the first request can go to a connection that the server already closed, and fail as a network error (spike, point f). The next request opens a new connection and gets `certificateChanged`. The retry of `snapshot-listing` turns this into one extra attempt.

## 7. Saved configuration (`config_migrations.dart`)

```dart
/// Keyed by the version they migrate from. Every spec that adds a persisted
/// field adds one entry here and bumps JsonConfigRepository.currentSchemaVersion.
const Map<int, ConfigMigration> configMigrations = <int, ConfigMigration>{1: migrateV1ToV2};

/// webdav-tls: adds plainHttpConfirmedFor and trustedCertificate (both null)
/// to every WebDAV remote. Works on a copy; leaves anything unexpected as it is.
Map<String, Object?> migrateV1ToV2(Map<String, Object?> doc);
```

`JsonConfigRepository`: `currentSchemaVersion = 2`; the `migrations` parameter defaults to `configMigrations` (today it defaults to an empty map, so `main.dart` would hit `StateError('No migration from config version 1')` on every existing file). The existing tests that inject their own table and version keep doing so.

One fix in `_load` comes with this: after a migration, `AppConfig.fromJson(doc)` is called outside the `try` that sends a `FormatException` to `_recoverCorrupt`. So a migrated file with a bad field would crash the app at start instead of being kept as a `.corrupt-` copy. The parse after migration moves into the same `try`, and the `.v1.bak` copy is made before it either way (WT5.4). The `.v1.bak` backup is written from the text that was read rather than by copying the file again, so a second instance that migrated in between cannot turn the backup into a version 2 file.

The migration itself only adds two `null` keys. The fields would also default to null without it, because `fromJson` treats them as optional. It exists to keep the rule of project-foundation (every new persisted field bumps the version, so a version 1 app refuses the file instead of dropping the pin on its next save) and to give later specs a working table to extend.

## 8. Logging

The `webdav.request` warning of WD13.1 gets one more field for trust failures:

```
webdav.request  method=PROPFIND status=none error=StorageTrustRequired trust=certificateChanged
```

No fingerprint, subject, issuer, host or URL (WT6.2). The fingerprint is not secret, but the subject often holds a host name, and the log rule of WD13.2 keeps server names out. A support case can read the details in the UI.

## 9. Tests

### 9.1 Fixtures

`tool/make_webdav_test_certs.py` adds, without changing the existing files:

| File | What |
|---|---|
| `self_signed.pem/.key` | self-signed, `CN=localhost`, SAN `localhost`, `127.0.0.1`, `::1`, 20 years |
| `self_signed_renewed.pem/.key` | same subject and SAN, new key: the "renewed" certificate |
| `self_signed_expired.pem/.key` | self-signed, expired in 2021 |
| `*.sha256` | the SHA-256 of each DER, 64 lower-case hex, one line, from Python's `hashlib` |

`webdav_certificate_info_test.dart` compares `certificateInfoOf` on each fixture with its `.sha256` file, so the Dart hash is checked against a second implementation (WT7.1). The script must be run again with only the new files written: the existing fixtures are used by `webdav-remote` tests and the `webdav-rclone` job. A `--only self_signed` switch does that.

### 9.2 Fake server

`FakeWebDavServer.start` gains `plainHttp: true` (uses `HttpServer.bind`, `url` starts with `http://`) and keeps `cert:` for any fixture stem. `restart({String? cert})` closes the listener, binds the same port with another certificate and keeps the tree and the switches; existing client connections are closed by the server, so the client's next request opens a new connection. `DavHarness.make` gains `trust:` (default `DavTrust.system()`).

For "no byte reaches the server" (WT2.4) the test uses a raw `ServerSocket` on loopback that counts accepted connections, and an unconfirmed `http://` remote pointed at it. All seven operations run; the count stays 0.

### 9.3 Test list

| Test | File |
|---|---|
| Endpoint rules: `http://` valid with `isPlainHttp`, other schemes, `webDavOrigin` (case, default ports 80 and 443, IPv6, explicit port) | `webdav_endpoint_test.dart` |
| `formatFingerprint`, `CertificateInfo`, `CertificatePin` JSON, `selfSigned`, `isExpiredAt` | `certificate_test.dart` |
| `certificateInfoOf` of each fixture, as `dart:io` presents it, equals its `.sha256` | `webdav_certificate_info_test.dart` |
| `WebDavRemote` JSON round trip with and without the fields; `plainHttpConfirmed` and `activePin` for matching and other origins; `copyWith(url:)` keeps the fields for a path change and drops them for host, port or scheme; `trustCertificate` on `http://` throws | `models_test.dart` |
| Migration: v1 with WebDAV and storage folder remotes, every field kept, `.v1.bak` written; v2 round trip; a v1 repository refuses v2; odd shapes unchanged; a migrated file with a bad field goes to `.corrupt-` | `config_migrations_test.dart`, `json_config_repository_test.dart` |
| No pin, `self_signed`: `certificateUntrusted`, presented fingerprint and subject match the fixture, the server recorded no request | `webdav_tls_test.dart` |
| Pin `self_signed`: `remoteStorageContract` passes; `testRemoteStorage` passes | same |
| Pin `self_signed`, server `self_signed_renewed`: `certificateChanged` with both certificates, on every following call | same |
| Pin `self_signed`, a few calls, `restart(cert: 'self_signed_renewed')`, next call: `certificateChanged` (a new connection of a client that worked) | same |
| Pin `self_signed`, a 20 MiB `PUT` and `GET` over the pinned connection; after a restart with `self_signed_renewed`, a 5 MiB `PUT` fails with `certificateChanged` and no request (no cleanup `DELETE`) reaches the server | same |
| Pin `self_signed`, server `server` (trusted by the test CA through `clientFactory`): `certificateChanged`, and the factory was not called | same |
| Pin for another origin: ignored, system trust applies (`certificateUntrusted`) | same |
| Pin `self_signed_expired`, server `self_signed_expired`: works (D2) | same |
| Cancel in each state and the dropped-connection test of WD14.5, over a pinned connection | same |
| Existing certificate tests of `webdav_http_test.dart` (`other_server`, `expired_server`, `wrong_host_server`): now `certificateUntrusted` with details, not `StorageOtherError` | `webdav_http_test.dart` (changed) |
| Unconfirmed `http://`: `plainHttpNotConfirmed` for all seven operations, zero connections on the raw socket, no password read from the `SecretStore` | `webdav_plain_http_test.dart` |
| Confirmed `http://`: `remoteStorageContract` and `testRemoteStorage` pass against the fake server in `plainHttp` mode | same |
| `http://` to `https://` redirect: the new message, no second request | same |
| `DavHttp` created directly with an `http://` endpoint and `DavTrust.system()`: refused before connecting | same |
| Leak test of WD13.3 over confirmed `http://`, over a pinned connection, and through the three problems; no log field holds the fingerprint or the subject | `webdav_leak_test.dart` (extended) |

### 9.4 CI job `webdav-tls`

A new job next to `webdav-rclone`, so a trust failure is visible on its own. It downloads the same `rclone` release and runs:

```
WEBDAV_RCLONE_BIN=./rclone-v1.68.2-linux-amd64/rclone flutter test test/adapters/webdav_tls_rclone_test.dart
```

The test starts and stops `rclone` itself (`Process.start`), because the "changed" case needs a restart with another certificate on the same port: `rclone serve webdav <tmp> --addr 127.0.0.1:<port> --cert self_signed.pem --key self_signed.key --user test --pass <random>`, then the same with `self_signed_renewed`, and once without `--cert` for plain HTTP. Cases: untrusted rejected; pinned passes the contract and `testRemoteStorage`; restart with the renewed certificate gives `certificateChanged`; plain HTTP without confirmation sends nothing, with confirmation passes the contract. The variable is not named `RCLONE_*`, because `rclone` reads those as flags (the lesson of `webdav-remote`). The test skips when the variable is unset and fails when it is set and `rclone` does not start.

The prompt asks for "a WebDAV container". As in `webdav-remote`, the `rclone` binary is used instead: it runs the same in a sandbox and on the runner, and the test can restart it. `webdav-compat` adds containerized servers.

## 10. What the pin protects against

- **Protects:** after the user trusted the right certificate, someone on the network path (the home Wi-Fi, a hotel network) cannot present another certificate without the app refusing it, even one that a public CA issued for the same name.
- **Does not protect:** the first trust. If an attacker is in the path at that moment, the user sees the attacker's certificate. `docs/webdav.md` explains how to read the fingerprint on the server (`openssl x509 -noout -fingerprint -sha256 -in cert.pem`, or the server's admin page) to compare. It also does not help when the server's private key is stolen, and an expired pinned certificate keeps working (D2).
- **Plain HTTP protects nothing.** Anyone on the network path can read the Basic `Authorization` header (the password in Base64) and every save file, and can change files in transit. The UI warning of R2.6 must say so, and `docs/webdav.md` does. Using `http://` through an HTTP proxy (`http_proxy` on Linux) also sends the header to the proxy.

## 11. Open points and risks

1. **Spike on `badCertificateCallback`: done** (task 1, `spike/bad_certificate_callback.dart`, Dart 3.14.4 on Linux x86_64, loopback, the fixtures of 9.1). Results:
   - (a) The callback gets the **leaf**: for `self_signed` (subject = issuer `/CN=localhost`) and for `other_server` (subject `/CN=localhost`, issuer `/CN=Another test CA`), never the authority. D1 stands; `connectionFactory` is not needed.
   - (b) It can run **more than once per handshake**: twice for `self_signed_expired` (one call per verification error), once otherwise. Each call had the same certificate, and answering `true` every time was accepted. The callback gives the same answer for the same certificate, so this is harmless.
   - (c) With `SecurityContext(withTrustedRoots: false)` it runs for `server` (which the test CA signs), and `true` is accepted. This is how the strict pin of D1 works.
   - (d) With the test CA trusted, it runs for `expired_server` and `wrong_host_server`.
   - (e) After `false`: `HandshakeException` whose text holds `CERTIFICATE_VERIFY_FAILED: <reason>`, with the reason of the first error (`self signed certificate`, `unable to get local issuer certificate`, `certificate has expired`, `IP address mismatch`). Section 5.4 matches on `CERTIFICATE_VERIFY_FAILED`. The reason text exists, but D6 keeps it out of the data: it names only the first error, and its wording belongs to BoringSSL.
   - (f) After the server restarted on the same port with `self_signed_renewed`, the **first** request of the same client went to the pooled connection that the server had closed and failed with `HttpException: Connection closed before full header was received` (a `StorageNetworkError`, retried by the engine). The **second** request opened a new connection, the callback ran with the new certificate and the pin rejected it. No session reuse skipped the check.
   - (g) Accepting `self_signed` on one connection did not make the client accept `self_signed_renewed` on the next one, and going back to `self_signed` was accepted again.
   - Four parallel requests to a rejected server: four handshakes, four callback calls, all with the same certificate (risk 3).
   - A callback that throws makes the request fail with that error. `certificateInfoOf` must not throw; it only hashes and copies fields.
   - `DartSha256().hashSync(der)` from `cryptography` works in the callback and matches Python's `hashlib` (D5).
   - Binding the same port again right after `close(force: true)` works, so the fake server can restart in place (9.2).
   - Android is not part of the spike: it uses the same BoringSSL code path, and the manual test (WT8.2) checks it.
2. **Trust on first use.** The app cannot make the first decision safe; it can only show the fingerprint. Section 10.
3. **Shared rejected-certificate slot** (5.4). With parallel handshakes to one server, the details shown could come from another connection to the same address. Accepted. The slot is not cleared, so no failed call is left without details.
4. **Expired pins** (D2) are an owner decision.
5. **Strict pin and a later public certificate** (D1) needs one action by the user. `remotes-ui` must offer "stop trusting the saved certificate".
6. **Partial snapshots after a mid-push change** (section 6) are left on the server, because every request to it is refused. That is correct: the app cannot know the server is still the same one.
7. **No Android automation.** The instrumented tests cannot reach the fixture files and a loopback server as easily as the Linux tests. The manual test covers Android.
8. **Config writes from several app instances** (review of PR #15, deferred). `JsonConfigRepository` serializes writes within one process only. On Linux two instances can share the data folder, and an instance that loaded the file before another one saved can overwrite that save. This was already true for every setting. With this spec it can also drop a saved `http://` confirmation or pin, for example when a version 1 instance still running finishes a save after a version 2 instance migrated the file. The loss fails closed (the user is asked again; nothing is sent without trust), so it is not fixed here. The fix is a cross-process lock around load-modify-write in `JsonConfigRepository`, like the lock `secret-store` uses for its file, in a follow-up. The `.v1.bak` backup is written from the text that was read, so a concurrent migration cannot replace it with version 2 content (fixed in this spec, test in `config_migrations_test.dart`).
9. **Not included:** client certificates, importing a CA, trusting one certificate for several remotes, SPKI pinning (D3), detecting the reason for a certificate failure (D6), and HSTS-like upgrading of `http://` to `https://` (5.5).

## 12. Results of the build

Measured in the authoring sandbox (Flutter 3.50.4, Dart 3.14.4, Linux x86_64, loopback, `rclone` 1.68.2 from its release zip, Python `cryptography` 51 for the fixtures):

| Check | Result |
|---|---|
| Spike (section 11, point 1) | callback gets the leaf; strict pin through `withTrustedRoots: false` works |
| `certificateInfoOf` against the Python fingerprints | 7 of 7 fixtures |
| Contract suite, fake server, pinned `self_signed` | passes |
| Contract suite, fake server, confirmed `http://` | passes |
| `webdav_tls_rclone_test.dart` against `rclone` (self-signed, pinned contract, renewed certificate after restart, plain HTTP with and without confirmation) | 47 of 47 |
| `webdav_rclone_test.dart` (webdav-remote, unchanged trust path) | 24 of 24 |
| Leak test, extended to plain HTTP, pinned and the three problems | passes; a mutation that logged the subject made it fail |
| Whole suite | 1427 pass, 58 skipped; `dart format` and `flutter analyze --fatal-infos` clean |

One test fails in this sandbox and also failed before this spec's changes: `operation_log_test.dart` "stays under 1 MB across 10,000 appends" times out at 30 seconds on the sandbox's slow disk. It is not related to this spec.

Findings during the build: the first version of the callback compared the connection with the endpoint's host and port, so a pin saved for another port of the same host was accepted; it now compares with the pin's own origin (test "the pin is bound to the port it was given for"). A redirect error raised inside `send` would have been logged twice by the outer `catch`; it is passed through as already logged.

On GitHub Actions (commit 75741fd) every job passed, including `webdav-tls` on its first run and the log test above.

Not run: the 2.5 GiB `large` tests of `webdav-remote` (the system-trust path they use is unchanged), Android, a real Synology or Nextcloud, and `docs/manual-tests/webdav-tls.md`. D2 (expired pins) is still open for the owner.

