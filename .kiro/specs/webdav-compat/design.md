# Design: webdav-compat

Section numbers here are referred to by `tasks.md`. Requirement IDs (WC1 to WC8) refer to `requirements.md`; "WD<n>" and "WT<n>" refer to the `webdav-remote` and `webdav-tls` specs.

## 1. Project layout

```
lib/adapters/
  webdav_storage.dart                    # rename checks the destination (D3); PUT 500 checks the parent (F1)
  webdav_http.dart                       # slash redirect compared by decoded segments (D4)
  webdav_errors.dart                     # 400 to PUT, MKCOL, MOVE: "does not accept this name" (F2, WC3.11)
lib/platform/
  connection_test.dart                   # + step listShowsNew (F3, section 13)
test/
  adapters/webdav_server_test.dart       # NEW: replaces webdav_rclone_test.dart; runs against WEBDAV_TEST_SERVER (section 7)
  adapters/webdav_large_test.dart        # reads the same variables; size per server (D9); prints the time after the last byte
  adapters/webdav_answers_test.dart      # NEW: parses every captured answer (section 6.3)
  adapters/webdav_compat_fake_test.dart  # NEW: one test per fake-server switch added for a fix (WC8.1)
  adapters/webdav_cutting_proxy_test.dart  # NEW: the proxy against the fake server
  fakes/cutting_proxy.dart               # NEW: TCP proxy that cuts after N bytes (section 8)
  fakes/server_profiles.dart             # NEW: the known differences the tests expect (section 7.2)
  fakes/webdav_test_server.dart          # NEW: reads the variables of 7.1, builds storages and fresh folders
  fakes/fake_webdav_server.dart          # + switches for the fixes (section 5)
  fixtures/webdav/answers/<server>/      # NEW: captured answers (section 6)
tool/
  webdav_capture.dart                    # NEW: raw requests, writes the captures (section 6)
  webdav-servers/
    start.sh, stop.sh                    # NEW: start a server, wait, export the test variables (section 9)
    apache/Dockerfile, apache/httpd.conf, apache/entrypoint.sh
    nginx/Dockerfile, nginx/nginx.conf, nginx/entrypoint.sh
    nextcloud/IMAGE, nextcloud/setup.sh  # image tag and digest; occ commands after install
.github/workflows/ci.yml                 # job webdav-compat (matrix) replaces webdav-rclone (section 10)
docs/webdav.md                           # compatibility table (section 11.2)
docs/manual-tests/webdav-compat.md       # NEW
```

No new layer, no new package dependency, no change to `RemoteStorage`. `testRemoteStorage` gains one step, for a finding on nginx (section 13, F3; WC8.2).

## 2. Interface change

`RemoteStorage` and `StorageException` stay as they are. `ConnectionStep` gains `listShowsNew` between `createFolder` and `writeFile`, with the fixed message `hiddenNamesMessage` (F3). No code switches on `ConnectionStep` yet (`remotes-ui` will), so adding a value breaks nothing. The other fixes are inside `WebDavStorage`, `DavHttp` and `mapStatus`.

## 3. Choices

### 3.1 Decision D1: which servers, and how they run

| Server | In R10.7 | How it runs in CI | Taken |
|---|---|---|---|
| `rclone serve webdav` 1.68.2 | yes | release binary, as in `webdav-rclone` | yes, unchanged |
| Apache httpd 2.4, `mod_dav_fs` | yes | Docker image built from `debian:bookworm-slim` (pinned by digest) with `apache2` | yes |
| nginx, `dav` + `dav-ext` | yes | Docker image built from `debian:bookworm-slim` with `nginx-light` and `libnginx-mod-http-dav-ext` | yes |
| Nextcloud | yes | official image `nextcloud:<major>-apache`, pinned by digest, SQLite | yes |
| ownCloud 10 | yes | official `owncloud/server` image exists | no: manual. It shares the Sabre/DAV base with Nextcloud, so most of its answers are covered, and it needs a second database-backed setup of about the same weight |
| ownCloud Infinite Scale | no (not named) | Go server, different WebDAV code | no: not in R10.7 |
| Synology DSM | yes | no container exists | no: manual |

The prompt lists nginx among the servers checked by hand. It is in CI here because Debian packages the `dav-ext` module, so it costs one small image, and nginx is the server whose trailing-slash rules `webdav-remote` design 6 left unconfirmed.

Docker rather than `apt-get` on the runner: the image digest pins the server version, and the same `start.sh` runs on a developer machine. Apache and nginx run with `--network host`, listening on loopback ports chosen in their configuration, so the port the client uses is the port the server sees, and redirects that a server builds from its own port are correct. Nextcloud's image listens on port 80; it runs with `-p 127.0.0.1:8446:80`, which is safe because Nextcloud builds no absolute URL in WebDAV answers (to confirm in task 2).

| Server | Address the tests use | Transport |
|---|---|---|
| rclone | `https://127.0.0.1:8443/` | HTTPS, `server.pem` |
| Apache | `https://127.0.0.1:8444/dav/` | HTTPS, `server.pem` |
| nginx | `https://127.0.0.1:8445/dav/` | HTTPS, `server.pem` |
| Nextcloud | `http://127.0.0.1:8446/remote.php/dav/files/test/` | plain HTTP (D5) |

Apache and nginx serve under `/dav/` so that the server URL has a path, which exercises `requestRootSegments` against real hrefs.

### 3.2 Decision D2: find the folder itself by position, not by name (conditional)

Nextcloud normalizes path names to NFC before it stores them. A file uploaded as `cafe\u0301.sav` (NFD) comes back in a listing as `caf\u00e9.sav`. Today that breaks two things:

- `stat(path)` compares the `href` of the single `Depth: 0` response with the requested segments. They differ, so `stat` throws "The server's answer could not be read".
- `list(path)` on a folder whose own name was normalized finds neither the folder nor its children (all hrefs carry the NFC form of the folder), and throws the same error (WD5.5).

Options:

| Option | Cost | Problem |
|---|---|---|
| Normalize both sides to NFC before comparing | a Unicode normalization package (Dart has none built in) | a new dependency for one server; the name the client used still differs from the stored one |
| **Match by position below the base path** | about 30 lines in `webdav_storage.dart` | a server that rewrites a name in another way is accepted too (that is the intent) |
| Leave it, document | none | `pull` fails on any snapshot with an NFD name on Nextcloud |

Rule, applied after the existing exact match fails:

- The decoded segments must start with `requestRootSegments` exactly. A rewritten base path still fails (WD5.5), so a reverse proxy that changes the prefix is still reported.
- `stat` (`Depth: 0`): when the answer holds exactly one successful entry and it has as many segments as the request, it is the resource. Its `name` stays the requested one.
- `list` (`Depth: 1`): when no entry equals the request, the one entry with the request's segment count is the folder itself, if there is exactly one. Children are the entries with one more segment whose leading segments equal that entry's segments (as the server wrote them). Their names are the server's, and each still passes the `RelPath` check (WD5.4).

The decision is taken only if task 2 shows a CI server answering with a name other than the one sent. Otherwise this section records that it was not needed and the Unicode form row of the table says "kept as sent" for every server.

**Outcome: not taken.** Nextcloud 35 does store names in NFC, but it builds every `href` from the request path and adds the stored child names. So `stat` of `cafe\u0301.sav` answers with the NFD `href` that was sent, and a `Depth: 1` listing of an NFD folder answers with the NFD folder path and NFC child names (checked with `curl`, section 13). The exact match already works; only the listed child names differ, which no client rule can hide. `ServerProfile.storesNamesAsNfc` records it for the tests, and the table documents it.

What stays a limit even with D2: `list` returns the stored name, so a `pull` from Nextcloud writes `café.sav` in NFC even when the pushing device had NFD. Games on Linux and Android rarely write NFD names. The table says so (WC3.2).

### 3.3 Decision D3: `rename` checks the destination first

R4.7 says a push must fail rather than overwrite an existing snapshot. The client relies on `Overwrite: F` for that. A server that ignores the header replaces the destination silently, and none of the CI servers can show whether Synology does (it is checked only by hand). One `PROPFIND` `Depth: 0` on the destination before the `MOVE` costs one small request per rename; `push` renames once per snapshot and `testRemoteStorage` twice. If the destination exists, `rename` throws `StorageAlreadyExists` with the 412 message and sends no `MOVE`.

A destination created by someone else between the two requests is still not detected on a server that ignores `Overwrite: F`. The same race is accepted for `createFolder` (webdav-remote D9). `docs/webdav.md` says so in the compatibility section.

### 3.4 Decision D4: slash redirects compared by segments

`_isSlashRedirect` in `webdav_http.dart` compares `abs.path == '${url.path}/'` as strings. The client encodes every byte outside `A-Z a-z 0-9 - . _ ~`; a server that builds `Location` from its own decoded path may encode `(`, `)`, `'` or non-ASCII text differently (or in lower-case hex). Then a valid slash redirect reads as "The server moved this address".

New rule: same scheme, host and port, no query, the `Location` path ends with `/`, and `decodeHref(location path)` equals the decoded request segments. This is a fix on its own: it does not depend on task 2.

### 3.5 Decision D5: Nextcloud over plain HTTP

The Nextcloud image serves HTTP only; its TLS normally comes from a reverse proxy. Options: add a TLS proxy container in front, or test Nextcloud over a confirmed `http://` remote. The trust code is the same for every server and is already tested over HTTPS against rclone, Apache and nginx and over plain HTTP against rclone (`webdav-tls`). A proxy would add a second moving part that real setups configure in many ways. So Nextcloud runs over plain HTTP with `DavTrust.plainHttp(origin)`, and the manual test covers a real HTTPS Nextcloud.

### 3.6 Decision D6: no product detection

A fix that depends on the server product (from the `Server` header, `remote.php` in the URL, or properties like `oc:fileid`) works only for the products someone thought of, and it is a second code path that only one CI entry runs. Every fix here is a behavior that is right for all servers (D2, D3, D4). The test code can know the server (section 7.2); `lib/` cannot.

### 3.7 Decision D7: captures that drift do not fail the job

The saved answers are checked in. A fresh capture in CI can differ in dates, whitespace or the order of properties after a server image update. Failing on that would make CI red for no client bug. So the job prints the diff and uploads the fresh capture as an artifact, and fails only when the fresh answers do not parse to the expected entries (WC7.4). Updating the saved answers is a normal commit.

### 3.8 Decision D8: a TCP proxy to cut connections

The fake server can drop a connection after N bytes; a real server cannot be told to. A small TCP proxy (section 8) in the test process sits between the client and the server and closes both sockets after N bytes in one direction. It does not look into TLS, so it works for every server and every trust mode. What it cannot show through TLS is which requests were sent; the "no `DELETE` after a network error" check of WD14.5 therefore stays with the fake server, and on real servers the tests check the error, the time it took, and that a second upload repairs the file (WC4.2).

### 3.9 Decision D9: large files per server

The large test needs time and disk. rclone, Apache and nginx write the file to the runner's disk; Nextcloud writes a `.part` file and then moves it, through PHP. **Outcome:** 2.5 GiB everywhere; the whole Nextcloud entry took 5 minutes on the runner (section 13), so the fallback below was not needed. If the Nextcloud entry goes over the 30-minute budget (WC8.4), it runs with 1.1 GiB instead: the point of a large file on these servers is the body-size limits, and the defaults that matter (Apache `LimitRequestBody` and the Nextcloud image's `APACHE_BODY_LIMIT`) are 1 GiB. The 4 GiB + 1 arithmetic stays proven by the discarding fake server.

## 4. Expected differences

What each server was expected to answer, from its documentation or source, and what the capture of task 2 showed. "known" was seen in the `webdav-remote` runs, "docs" is documented, "guess" was to be confirmed. The right side of each cell is the captured answer (`test/fixtures/webdav/answers/<server>/summary.json`); a **bold** cell was not what was expected.

| Behavior | rclone 1.68.2 | Apache 2.4.72 `mod_dav_fs` | nginx 1.22.1 `dav` + `dav-ext` 3.0.0 | Nextcloud 35.0.4 | Client |
|---|---|---|---|---|---|
| `href` form | path, encoded (known) → upper hex, `; = & + @ :` raw | path, encoded (guess) → lower hex, `( ) ' ; = & + @ :` raw | path, encoded (guess) → upper hex, `( ) ' ; = & + @ :` raw | path, encoded except `( ) : @` (guess) → as guessed, lower hex | decoded by segments (WD5.3) |
| Folder `href` | trailing `/` (known) → yes | trailing `/` (guess) → yes | trailing `/` (guess) → yes | trailing `/` (guess) → yes | trailing empty segment ignored |
| `PROPFIND` on a folder without `/` | 207 (known) → 207 | 207 or 301 (guess) → 301, `Location` lower hex and `( )` raw | 207 or 301 (guess) → 207 | 207 (guess) → 207 | D4 |
| `MKCOL` on an existing folder | 201 (known) → 201 | 405 (docs) → 405 | 405 (guess) → 405 | 405 (guess) → 405 | `stat` first (WD6.1) |
| `MKCOL` without `/` | accepted (known) → 201 | accepted (guess) → 201 | 409 (guess) → 409 | accepted (guess) → 201 | always sends `/` |
| `MKCOL` with a missing parent | — → 409 | — → 409 | — → 409 | — → 409 | 409 mapped |
| `PUT` with a missing parent | — → 409 | — → 409 | — → **500** | — → **404** | F1 for the 500; 404 is already `StorageNotFound` |
| `MOVE` onto existing, `Overwrite: F` | 412 (guess) → 412, target kept | 412 (docs) → 412 | 412 (guess) → 412 | 412 (guess) → 412 | 412 mapped; D3 checks first |
| `MOVE` of a folder without `/` | — → 201 | — → 301 | — → 400 | — → 201 | always sends `/` |
| `DELETE` folder without `/` | 204 (known) → 204 | 204 (guess) → **301** with `/` | 409 (guess) → 409 | 204 (guess) → 204 | 409 retried with `/`; slash redirect followed (D4) |
| `GET` on a folder | — → 405 | — → 301 | — → 301 | — → 200 | never sent |
| `getcontentlength` on folders | absent (guess) → absent | absent (guess) → in a 404 `propstat` | absent (guess) → absent | absent (guess) → absent | folder size is null |
| `getcontentlength` on files | present (known) → present | present (guess) → present | present (guess) → present | present (guess) → present | `HEAD` fallback unused |
| Partial file after a cut `PUT` | possible (guess) → **kept, 15.9 MiB of 32 MiB** | none (guess) → none | none (docs) → none | none (docs) → none | not cleaned up after a network error (WD7.5) |
| Chunked `PUT` | accepted (guess) → 201, right size | accepted (guess) → 201, right size | accepted (docs) → 201, right size | may store a short file (guess) → **201, right size** | never sent |
| Default upload limit | none (known) | 1 GiB (docs) | 1 MiB (docs) | 1 GiB, `APACHE_BODY_LIMIT` (docs) | 413 mapped to "no space or too big" |
| Unicode form of names | as sent (known) → as sent | as sent (guess) → as sent | as sent (guess) → as sent | NFC (guess) → NFC in child names, request path echoed | D2 not needed |
| Names refused | none (known) → none | none (guess) → none | none (guess) → none | `.htaccess` and configured names (guess) → **`*.part`: 400** | F2 |
| Dot names in a `Depth: 1` listing | — → listed | — → listed | — → **left out** | — → listed | F3 |
| Absolute URLs in answers | no (known) → no | `Location` only (guess) → `Location` only | `Location` only (guess) → `Location` only | none (guess) → none | |

The upload limits are not client bugs; the CI configurations raise them (section 9) and the table in `docs/webdav.md` tells users which setting to change (WC1.7).

## 5. Client fixes

Each fix has a switch in `FakeWebDavServer` that mimics the server and a test in `webdav_compat_fake_test.dart` that fails without the fix (WC8.1).

| Fix | Fake switch | Test |
|---|---|---|
| D3 destination check | `ignoreOverwrite`: `MOVE` replaces an existing destination even with `Overwrite: F` | rename onto an existing file and an existing folder throws `StorageAlreadyExists`, the destination is unchanged, and no `MOVE` was recorded |
| D4 slash redirect | `slashRedirectEncoding(lowerHex \| keepReserved)`: the 301 `Location` is encoded in another style | `stat` and `delete` of folders with awkward names follow the redirect once |
| D2 positional self | not taken (section 3.2), so no switch | |
| D4 slash redirect | `apacheSlashRedirects`: a request for a folder without `/` gets a 301 whose `Location` is encoded as Apache writes it (lower-case hex, `( ) ' & ; = @ : +` raw) | `stat`, `rename` and `delete` of folders with every awkward name follow the redirect; the whole contract passes with the switch on; a redirect to another folder still fails |
| F1 `PUT` 500 with a missing folder | `put500WhenParentMissing` | `upload` into a missing folder throws `StorageNotFound`; a 500 with the folder there stays `StorageNetworkError`; a missing base path names the base path; a cancel during the folder check ends within 1 s with `StorageCancelled`; a check that runs out of the `cleanup` limit keeps the network error; the whole contract passes with the switch on |
| F2 refused names | `refuseNamesEndingWith('.part')` | `upload`, `createFolder` and `rename` to such a name throw `StorageOtherError` with `nameRefusedMessage` |
| F3 dot names left out | `hideDotNames` | `testRemoteStorage` stops at `listShowsNew` with `hiddenNamesMessage` and leaves nothing behind |

The `D4` row's switch replaces the `slashRedirectEncoding` switch that was planned: one switch that copies the captured Apache encoding is closer to a real server than two synthetic styles. With the fixes removed from `lib/` (checked by stashing them), the tests that check a fix failed: D3 2, D4 1, F1 3 (including the contract with the nginx-style switch), F2 1. The F3 test was written with its fix; without the new step `testRemoteStorage` passes and the test fails. The other tests in the file pin behavior that already held. Section 13 lists every finding with the fix or the reason there is none.

## 6. Captured answers (`tool/webdav_capture.dart`)

### 6.1 Requests

The tool takes the same environment variables as the server test (section 7.1), makes a fresh folder `cap-<random>` under the base path, and sends raw `dart:io` requests with the same headers and `PROPFIND` body as `WebDavStorage`:

| Case | Request | Saved |
|---|---|---|
| `list` | `PROPFIND` `Depth: 1` on a folder with a file, a subfolder `dir (1) é`, an awkward-name file, an empty file, an NFD-name file, an emoji name, `game.part` and `.hidden.sav` (`captureFiles` in the tool) | status, body; the `PUT` status of each file (`put-layout`) |
| `stat-folder-slash`, `stat-folder-noslash` | `PROPFIND` `Depth: 0` on the subfolder with and without `/` | status, `Location`, body |
| `stat-file`, `stat-nfd-file`, `stat-missing` | `PROPFIND` `Depth: 0` | status, body |
| `mkcol-exists`, `mkcol-noslash`, `mkcol-noparent` | `MKCOL` | status |
| `move-exists-file`, `move-exists-folder` | `MOVE`, `Overwrite: F`, onto an existing target | status, whether the target changed |
| `move-folder-noslash` | `MOVE` of a folder without `/` on both URLs | status |
| `delete-folder-noslash` | `DELETE` without `/` | status, `Location` |
| `put-chunked` | `PUT` of 1 MiB with `Transfer-Encoding: chunked` | status, size stored |
| `put-noparent` | `PUT` into a missing folder | status |
| `get-folder` | `GET` on a folder | status |
| `head-file` | `HEAD` | status, `Content-Length` |
| `options` | `OPTIONS` on the base path | status, `DAV`, `Allow` |

It also saves `summary.json` (case to status and the notes above), the `Server` header, and the version that `start.sh` exported as `WEBDAV_TEST_SERVER_VERSION`. `CAPTURE_TRACE=1` prints each request (redacted) to stderr.

### 6.2 Redaction

Before writing, the tool replaces the origin with `{origin}`, the path of the server URL with `{root}` (which also removes a user ID in a Nextcloud path), and the folder name with `{cap}`. `{root}` is replaced only where a path starts (a `Location`, after `>` in an `href`, after `{origin}`): the first version replaced `/dav` inside Apache's property namespace `http://apache.org/dav/props/`. It writes no request headers at all, so no `Authorization`. Dates stay as they are (their format is what the parser test needs). `webdav_answers_test.dart` scans every saved file for `Authorization`, `Basic `, the CI ports and `127.0.0.1` and fails if it finds one (WC7.2).

### 6.3 Parser test

For each server folder, `webdav_answers_test.dart` starts the fake server, substitutes the placeholders with its origin, prefix and a folder `cap`, and serves the captured body through the existing `propfindBody` switch. The real `WebDavStorage.list` and `stat` read it, so no code had to move out of `webdav_storage.dart`. The test checks the expected entries (names after the server profile, types, file sizes, null folder sizes, dates present), `stat` of a file, a folder and the NFD name, the summary's cases, and the secret scan. A server whose URL has no path (rclone) has no `{root}`; the fake then runs with an empty prefix. It runs in `check`, and in each `webdav-compat` entry on the fresh capture.

## 7. Server test (`webdav_server_test.dart`)

### 7.1 Variables

| Variable | Meaning |
|---|---|
| `WEBDAV_TEST_SERVER` | `rclone`, `apache`, `nginx`, `nextcloud`, or a free name for a manual run |
| `WEBDAV_TEST_URL`, `WEBDAV_TEST_USER`, `WEBDAV_TEST_PASSWORD` | as today |
| `WEBDAV_TEST_CA` | as today; unset means `test/fixtures/webdav/ca.pem` |
| `WEBDAV_TEST_PLAIN_HTTP` | `1` for an `http://` URL; the test uses `DavTrust.plainHttp(origin)` |
| `WEBDAV_TEST_SYSTEM_TRUST` | `1` for a manual run against a server with a public certificate; no `clientFactory` |
| `WEBDAV_TEST_LEGACY_URL` | second URL (Nextcloud `remote.php/webdav/`) for WC3.8; required when the server's profile has `hasLegacyUrl`, optional otherwise |

`WEBDAV_RCLONE_BIN` is not read by the server test; it only tells `start.sh rclone` (and `webdav_tls_rclone_test.dart`) where the binary is.

As today, the file skips when `WEBDAV_TEST_URL` is unset and fails when it is set and the server does not answer.

### 7.2 Server profiles (`server_profiles.dart`)

```dart
final class ServerProfile {
  final bool storesNamesAsNfc;            // Nextcloud: listings show NFC (WC3.2)
  final List<String> refusedNameEndings;  // Nextcloud: '.part' (F2)
  final bool hidesDotNames;               // nginx dav-ext (F3)
  final bool hasLegacyUrl;                // Nextcloud: the legacy-URL test must run (WC3.8)
  bool refuses(String name);
  String? listedName(String name);        // null when the listing leaves it out
}
const Map<String, ServerProfile> serverProfiles = {
  'rclone': ServerProfile(), 'apache': ServerProfile(),
  'nginx': ServerProfile(hidesDotNames: true),
  'nextcloud': ServerProfile(storesNamesAsNfc: true, refusedNameEndings: ['.part'], hasLegacyUrl: true),
};
```

Each field's doc comment holds the reason, in the same words as the table in `docs/webdav.md`. `listedName` maps only `e` + U+0301 to `é`, which is the only NFD sequence the tests use; the test code has no Unicode library either.

An unknown server name gets the default profile: names stored as sent, none refused, dot names listed, no legacy URL. A manual run against a known product uses its name. A field is added only for a difference the client cannot hide and that the table documents (WC2.3).

### 7.3 Groups

1. `remoteStorageContract` on fresh base folders.
2. `testRemoteStorage` passes, leaves nothing; on a server that hides dot names it stops at `listShowsNew`, still leaving nothing.
3. Awkward names at every level (the existing list plus `cafe\u0301`), with the expected listed name from the profile.
4. Remote layout: `.partial-2025-01-15_08-00-00_laptop/` with two files and a subfolder, renamed to the snapshot name, listed, sizes checked, deleted; `.save-sync-test-<hex>` folder created and deleted (WC3.10).
5. D3 on a real server: rename onto an existing file and folder is refused, target unchanged.
5a. F1: an upload into a missing folder is `StorageNotFound`.
5b. F2: `save.part` is refused with `nameRefusedMessage` where the profile says so, and stored elsewhere.
6. Dropped connections through `CuttingProxy` (section 8).
7. Legacy URL, when set.
8. Wrong password, last (WC2.5).

`tearDownAll` tries to delete every base folder the file made (`TestServer.cleanUp`), and the large test does the same. Cleanup is best effort: it tries every folder, prints the ones it could not delete (`left on the server: …`) for manual cleanup, and does not fail the run. A killed run leaves its folders too.

## 8. Cutting proxy (`cutting_proxy.dart`)

```dart
final class CuttingProxy {
  static Future<CuttingProxy> start(InternetAddress host, int port);  // listens on 127.0.0.1:0
  int get port;
  void cutUpstreamAfter(int bytes);    // client to server, counted from the first byte of the next connection
  void cutDownstreamAfter(int bytes);  // server to client
  void clear();
  Future<void> close();
}
```

The test does not change the storage's URL. `TestServer.storage(viaProxy: port)` gives the storage a client whose `connectionFactory` opens a TCP connection to `127.0.0.1:<port>` and, for `https`, runs TLS over it with `SecureSocket.secure(host: <server host>)`. So the certificate is checked against the real host name and the `Host` header stays the real one, and the proxy works for a server on another machine (review finding on the first version, which only replaced the port). `cuts` counts only the cuts the proxy made at its byte limit.

Each accepted socket gets its own upstream socket, and bytes are piped both ways with back-pressure (`pause` when the other side's `flush` is pending). When the count passes the limit, both sockets are destroyed. Counting starts per connection; the test arms the cut, makes one storage with a fresh `HttpClient` (no pooled connection) and sends one request.

Since the URL stays the server's, the plain HTTP trust for Nextcloud is the server's origin, and Nextcloud's `trusted_domains` sees its own address.

Tests (WC4): cut a 32 MiB `PUT` after 16 MiB upstream; cut a 32 MiB `GET` after 16 MiB downstream. Both end in `StorageNetworkError` within the `putReply` and `downloadStall` limits, set to 30 s for these tests. Both tests also check that the proxy made exactly one cut, and the `GET` test that some body bytes arrived. Then a direct upload of the same path succeeds and `stat` shows 32 MiB. Whether a partial file was left after the cut is read with `stat` before the repair and printed for the table, not asserted.

## 9. Server setup

### 9.1 `start.sh <server>` and `stop.sh <server>`

Makes a random password, starts the server (rclone from `WEBDAV_RCLONE_BIN`, or a download of release `WEBDAV_RCLONE_RELEASE`, default 1.68.2, into the state folder), waits up to 120 s (Nextcloud installs on first start) for a `PROPFIND` `Depth: 0` to answer 207, prints the server version, and writes the variables of 7.1 to `$GITHUB_ENV` when it is set, or prints `export` lines otherwise. The rclone download has a 30 s connect and 5 minute total limit, every readiness `curl` a 5 s connect and 10 s total limit, every `docker exec occ` a 20 s limit, and the waits are deadlines on wall time. On a timeout it prints the server log and exits non-zero (WC1.6). It always sets `WEBDAV_TEST_PLAIN_HTTP` (0 or 1), and outside Actions prints `unset WEBDAV_TEST_LEGACY_URL` for servers without one, so variables from a server started earlier in the same shell do not carry over. The password goes to `::add-mask::` first when running on Actions.

### 9.2 Apache (`tool/webdav-servers/apache/`)

- Image: `debian:bookworm-slim@sha256:8fc2…e2c`, `apache2` and `apache2-utils` (2.4.72-1~deb12u1). The container runs as `www-data` from the start, so Apache never switches users.
- `httpd.conf` is self-contained (no Debian `apache2.conf`): modules `mpm_event`, `authn_core`, `authn_file`, `authz_core`, `authz_user`, `auth_basic`, `dir`, `mime`, `socache_shmcb`, `ssl`, `dav`, `dav_fs`. `mod_dir` is loaded because a default install has it, and it is what sends the slash redirects of D4.
- `Listen 127.0.0.1:8444`, TLS with `server.pem` and `server.key` mounted read-only.
- `<Directory /srv/www/dav>`: `Dav On`, `AuthType Basic`, `AuthUserFile /tmp/dav.htpasswd`, `Require valid-user`. `DavLockDB /tmp/DavLock`.
- `LimitRequestBody 0` (the default 1 GiB refuses large saves; WC1.7).
- The entry point writes the password file with `htpasswd -b -m` (APR MD5). bcrypt is checked on every request and would slow 10,000 requests; this is a throwaway test server.

### 9.3 nginx (`tool/webdav-servers/nginx/`)

- Image: same base, `nginx-light` (1.22.1-9+deb12u12) and `libnginx-mod-http-dav-ext` (3.0.0-3), running as `www-data`, temp paths in `/tmp`.
- `listen 127.0.0.1:8445 ssl`, same certificate.
- `location /dav/`: `root /srv`, `dav_methods PUT DELETE MKCOL COPY MOVE`, `dav_ext_methods PROPFIND OPTIONS`, `create_full_put_path off` (on would make a `PUT` into a missing folder succeed and break the contract test "upload into a missing folder throws `StorageNotFound`"), `dav_access user:rw`, `client_max_body_size 0` (default 1 MiB; WC1.7), `client_body_temp_path /srv/.tmp` on the same file system, `auth_basic` with a file written by `openssl passwd -apr1`.
- `/srv/.tmp` is outside `/srv/dav/`, so it never shows in a listing.

### 9.4 Nextcloud (`tool/webdav-servers/nextcloud/`)

- `IMAGE` holds `nextcloud:35.0.4-apache@sha256:8c1f…cfe1`, the newest release when task 1 ran.
- Environment: `SQLITE_DATABASE=nextcloud`, `NEXTCLOUD_ADMIN_USER=test`, `NEXTCLOUD_ADMIN_PASSWORD=<random>`, `NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1`, `APACHE_BODY_LIMIT=0` (default 1 GiB; WC1.7).
- `setup.sh`, after `occ status` says installed: `occ config:system:set auth.bruteforce.protection.enabled --type=boolean --value=false` (WC2.5), and `occ app:disable` for apps that only slow the first requests (`firstrunwizard`, `dashboard`, and others listed in the file).
- The random password is 32 hex digits. The install accepted it on the runner; the password policy app needed no change.
- The install takes about 40 seconds on the runner; `start.sh` waits up to 300 s for `occ status` to say installed, then up to 120 s for a 207.

## 10. CI job

```yaml
webdav-compat:
  name: WebDAV against ${{ matrix.server }}
  needs: check
  runs-on: ubuntu-24.04
  timeout-minutes: 30
  strategy:
    fail-fast: false
    matrix:
      server: [rclone, apache, nginx, nextcloud]
  env:
    WEBDAV_RCLONE_RELEASE: "1.68.2"
  steps:
    - checkout, flutter-action, flutter pub get      # as the other jobs
    - name: Start ${{ matrix.server }}
      run: tool/webdav-servers/start.sh ${{ matrix.server }}
    - name: Contract, connection test, compatibility and large files
      env: { RUN_LARGE: "1" }
      run: flutter test test/adapters/webdav_server_test.dart test/adapters/webdav_large_test.dart
    - name: Capture answers
      if: always()
      run: |
        dart run tool/webdav_capture.dart --out "$RUNNER_TEMP/answers/${{ matrix.server }}"
        diff -ru -I getlastmodified test/fixtures/webdav/answers/${{ matrix.server }} "$RUNNER_TEMP/answers/${{ matrix.server }}" || true
        WEBDAV_ANSWERS_DIR="$RUNNER_TEMP/answers" flutter test test/adapters/webdav_answers_test.dart
    - uses: actions/upload-artifact@v4
      if: always()
      with: { name: "webdav-answers-${{ matrix.server }}", path: "${{ runner.temp }}/answers", retention-days: 14 }
    - name: Server log
      if: failure()
      run: tool/webdav-servers/stop.sh ${{ matrix.server }} --log
```

`runs-on: ubuntu-24.04` instead of `ubuntu-latest` because the job depends on Docker behavior of the runner image. The `webdav-rclone` job is removed; its large test moves into the `rclone` entry. `webdav-tls` stays.

## 11. Documentation

### 11.1 `docs/webdav.md`

The sentence "Nextcloud, ownCloud, Apache `mod_dav`, nginx `dav-ext` and Synology are covered by the `webdav-compat` spec; until then their behavior is not confirmed" is replaced by the table. A section per server gives the URL form and the settings to change. Nextcloud's section covers `remote.php/dav/files/<user-id>/` and the legacy `remote.php/webdav/`, finding the user ID (Settings > Personal info, or the WebDAV address shown under Files settings), and app passwords for accounts with two-factor login.

### 11.2 Tables

`docs/webdav.md`, "Server compatibility", holds the server table (version, tested in CI or by hand, URL form, settings to change, result) and the differences table (one row per behavior of section 4, one column per CI server, and what the app does). The values are those of section 13.

### 11.3 `docs/manual-tests/webdav-compat.md`

For ownCloud and Synology (and any other server): enable WebDAV, create a user and a test folder, then on a Linux machine with this repository run

```
export WEBDAV_TEST_SERVER=synology WEBDAV_TEST_URL=https://nas.local:5006/saves/
export WEBDAV_TEST_USER=… WEBDAV_TEST_PASSWORD=… WEBDAV_TEST_SYSTEM_TRUST=1
RUN_LARGE=1 flutter test test/adapters/webdav_server_test.dart test/adapters/webdav_large_test.dart
dart run tool/webdav_capture.dart --out "test/fixtures/webdav/answers/$WEBDAV_TEST_SERVER"
```

The capture folder is named after `WEBDAV_TEST_SERVER`, because `webdav_answers_test.dart` picks the profile by folder name. The variables are exported so that both commands get them. For a self-signed server, unset `WEBDAV_TEST_SYSTEM_TRUST` and set `WEBDAV_TEST_CA` to its certificate. Then fill the row: version, date, app commit, results, and commit the captures after checking them for secrets. The large test needs 2.5 GiB free on the server.

## 12. Open points and risks

1. **nginx with `dav-ext` is not usable** (F3). The client cannot see names that the server leaves out of a listing, so the only safe answer is a failing "Test connection". A `pull` from such a server would not see a dot file in a snapshot, and the exact copy (R5.8) would delete it locally, with the local backup (R5.7) as the only copy. `push` and `pull` should keep relying on "Test connection" having passed; a check in `pull` itself is a decision for that spec.
2. **Docker in the authoring sandbox.** Not available. Apache, nginx and Nextcloud ran there from the same Debian packages and the same Nextcloud image, unpacked with `crane export` into a `chroot`, as an unprivileged user, with the configurations of this spec. The Dockerfiles, `start.sh` and the CI job themselves ran only on the runner, and passed on their first run.
3. **Nextcloud and `.part` names** (F2). A game that writes `*.part` files cannot push to Nextcloud. The message says the server refused the name. Whether `push` should check names before it uploads is for the `push` spec.
4. **`putReply`** (10 minutes) is kept: the longest time after the last byte of a 2.5 GiB `PUT` was 23 seconds (Nextcloud in the sandbox), under a quarter of the limit (WC5.2). Synology stays unmeasured until someone runs the manual steps.
5. **500 as transient** is kept. nginx answers 500 for a permanent condition (a `PUT` into a missing folder); F1 handles that case with a check instead of removing 500 from the list (WC3.12). No other permanent 500 was seen.
6. **Reverse proxies.** No CI server runs behind one. The WD5.5 error stays the only handling, as webdav-remote design 6.1 decided; no per-product rule is added (D6).
7. **The Debian packages** are pinned: both Dockerfiles read a snapshot of the Debian archive (`debian-snapshot.sources`, 2026-12-28 on `snapshot.debian.org`) and install the server packages at fixed versions, so a rebuild installs the versions the table names. The cost is a dependency on `snapshot.debian.org`, which is slower than the normal mirrors and limits heavy use; a build that fails there fails the entry with an `apt-get` error, not with a different server.
8. **ownCloud and Synology** are not checked yet (WC6.2).

## 13. Results of the build

### 13.1 Findings

| ID | Server | What happened | Fix |
|---|---|---|---|
| D4 | Apache | A folder addressed without `/` gets a 301 whose `Location` has lower-case hex and `( )` raw (`dir%20(1)%20%c3%a9/`). The client compared the raw string with its own encoding (`dir%20%281%29%20%C3%A9`), so `stat`, `rename` and `delete` of such a folder failed with "The server moved this address". | Compare by origin and decoded segments (`webdav_http.dart`). |
| F1 | nginx | A `PUT` into a missing folder answers 500. 500 is transient, so the contract test "upload into a missing folder throws `StorageNotFound`" failed, and the sync engine would retry it. | After a 500 to a `PUT`, one `PROPFIND` `Depth: 0` on the parent. Only its status is used and its body is never read; the whole check is limited to `DavLimits.cleanup` (5 s) and follows the upload's cancel token. Missing: `StorageNotFound` (or the base path message). Otherwise, or when the check fails or runs out of time: the transient error. A cancel: `StorageCancelled`. |
| F2 | Nextcloud | A `PUT` of `game.part` answers 400 with `".part" is a forbidden file type`. The message was "The server refused the request (HTTP 400)". | A 400 to `PUT`, `MKCOL` or `MOVE` maps to `nameRefusedMessage`: "The server does not accept this file or folder name. Rename it, or check the server's rules for names." The app's requests are well formed, so a 400 to these methods is about the name. |
| F3 | nginx | `dav-ext` leaves names that start with `.` out of `Depth: 1` listings (`.partial-…` folders and `.hidden.sav`), while `Depth: 0` and `GET` find them. Found by the awkward-names test (`.hidden`). | No client fix is possible. `testRemoteStorage` gains the step `listShowsNew`: after creating `.save-sync-test-<hex>`, it lists the base path and fails with `hiddenNamesMessage` when the folder is missing. "Test connection" on nginx `dav-ext` now fails at that step. |
| D2 | Nextcloud | Names are stored in NFC, but `href`s echo the request path. | Not needed (section 3.2). Listed child names are NFC; documented. |
| — | rclone | Keeps the part of a cut `PUT` that arrived (15.9 of 32 MiB). | None needed: WD7.5 leaves cleanup after a network error to the caller, and a repeated `PUT` replaces the file (tested). |
| — | all | `Overwrite: F` was honored everywhere. | D3 is kept as the second line of defense for servers outside CI. |

The change to `testRemoteStorage` (WC8.2, WD12.2): server nginx `dav-ext`, new step `listShowsNew` between `createFolder` and `writeFile`.

### 13.2 Measurements

Large-file test, 2.5 GiB up and down (`webdav_large_test.dart`). "After the last byte" is the time from handing over the last chunk to the end of `upload`, which includes the reply to the `PUT` and the size check.

| Server | Where | Up | After the last byte | Down | Peak memory growth up / down |
|---|---|---|---|---|---|
| rclone 1.68.2 | runner | 35 s | 69 ms | 63 s | 23 / 12 MiB |
| Apache 2.4.72 | runner | 25 s | 60 ms | 50 s | 20 / 12 MiB |
| nginx 1.22.1 | runner | 48 s | 94 ms | 101 s | 26 / 8 MiB |
| Nextcloud 35.0.4 | runner | 16 s | 2.4 s | 4 s | 16 / 82 MiB |
| rclone | sandbox | 32 s | 74 ms | 83 s | 20 / 15 MiB |
| Apache | sandbox | 33 s | 81 ms | 66 s | 21 / 13 MiB |
| nginx | sandbox | 33 s | 74 ms | 82 s | 20 / 14 MiB |
| Nextcloud | sandbox | 41 s | 23 s | 3 s | 16 / 67 MiB |

Downloads over TLS (rclone, Apache, nginx) took 12 to 28 times as long as the plain HTTP download from Nextcloud, on the runner and in the sandbox, while uploads over TLS were not slow. The cause is probably TLS reading on the client side, since three different servers show it; it was not investigated further. It is not a compatibility problem; it is noted for the sync engine's progress estimates.

Cut connections (WC4): every server ended the cut `PUT` and `GET` with `StorageNetworkError` within a few seconds, and the repair upload worked everywhere.

### 13.3 Runs

- Authoring sandbox (Flutter 3.50.4, servers in a `chroot`, section 12 point 2): `webdav_server_test.dart` passes against all four servers (30 tests and 1 skip on rclone, Apache and nginx; 31 on Nextcloud with the legacy URL); `webdav_large_test.dart` passes against all four; the whole `flutter test` passes (1559 tests), with `dart format` and `flutter analyze --fatal-infos` clean.
- GitHub Actions, commit 91d9bc5: every job of `ci.yml` passed, including the four `webdav-compat` entries on their first run (rclone 6 min, Apache 6 min, nginx 9 min, Nextcloud 5 min), and `android-instrumented.yml` passed. The capture diff showed only a different order of entries in Apache's listing, which the parser does not depend on (D7).
- The earlier run on the spec commit had one failure, the Android debug build (Robolectric jar transform), unrelated to this spec; it passed on the next commit without a change.
