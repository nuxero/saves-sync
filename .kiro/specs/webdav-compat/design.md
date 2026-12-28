# Design: webdav-compat

Section numbers here are referred to by `tasks.md`. Requirement IDs (WC1 to WC8) refer to `requirements.md`; "WD<n>" and "WT<n>" refer to the `webdav-remote` and `webdav-tls` specs.

## 1. Project layout

```
lib/adapters/
  webdav_storage.dart                    # rename checks the destination (D3); positional self entry (D2, if task 2 confirms)
  webdav_http.dart                       # slash redirect compared by decoded segments (D4)
  webdav_errors.dart                     # only if task 2 finds a "name not allowed" status (WC3.11)
test/
  adapters/webdav_server_test.dart       # NEW: replaces webdav_rclone_test.dart; runs against WEBDAV_TEST_SERVER (section 7)
  adapters/webdav_large_test.dart        # reads the same variables; size per server (D9)
  adapters/webdav_answers_test.dart      # NEW: parses every captured answer (section 6.3)
  adapters/webdav_compat_fake_test.dart  # NEW: one test per fake-server switch added for a fix (WC8.1)
  fakes/cutting_proxy.dart               # NEW: TCP proxy that cuts after N bytes (section 8)
  fakes/server_profiles.dart             # NEW: the known differences the tests expect (section 7.2)
  fakes/fake_webdav_server.dart          # + switches for the fixes (section 5)
  fixtures/webdav/answers/<server>/      # NEW: captured answers (section 6)
tool/
  webdav_capture.dart                    # NEW: raw requests, writes the captures (section 6)
  webdav-servers/
    start.sh, stop.sh                    # NEW: start a server, wait, export the test variables (section 9)
    apache/Dockerfile, apache/dav.conf, apache/entrypoint.sh
    nginx/Dockerfile, nginx/dav.conf, nginx/entrypoint.sh
    nextcloud/IMAGE, nextcloud/setup.sh  # image tag and digest; occ commands after install
.github/workflows/ci.yml                 # job webdav-compat (matrix) replaces webdav-rclone (section 10)
docs/webdav.md                           # compatibility table (section 11.2)
docs/manual-tests/webdav-compat.md       # NEW
```

No new layer, no new package dependency, no change to `RemoteStorage` or `testRemoteStorage` (WC8.2).

## 2. Interface change

None. `RemoteStorage`, `StorageException` and `testRemoteStorage` stay as they are. The fixes are inside `WebDavStorage` and `DavHttp`.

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

What stays a limit even with D2: `list` returns the stored name, so a `pull` from Nextcloud writes `café.sav` in NFC even when the pushing device had NFD. Games on Linux and Android rarely write NFD names. The table says so (WC3.2).

### 3.3 Decision D3: `rename` checks the destination first

R4.7 says a push must fail rather than overwrite an existing snapshot. The client relies on `Overwrite: F` for that. A server that ignores the header replaces the destination silently, and none of the CI servers can show whether Synology does (it is checked only by hand). One `PROPFIND` `Depth: 0` on the destination before the `MOVE` costs one small request per rename; `push` renames once per snapshot and `testRemoteStorage` twice. If the destination exists, `rename` throws `StorageAlreadyExists` with the 412 message and sends no `MOVE`.

A destination created by someone else between the two requests is still not detected on a server that ignores `Overwrite: F`. The same race is accepted for `createFolder` (webdav-remote D9).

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

The large test needs time and disk. rclone, Apache and nginx write the file to the runner's disk; Nextcloud writes a `.part` file and then moves it, through PHP. The test runs 2.5 GiB everywhere. If the Nextcloud entry goes over the 30-minute budget (WC8.4), it runs with 1.1 GiB instead: the point of a large file on these servers is the body-size limits, and the defaults that matter (Apache `LimitRequestBody` and the Nextcloud image's `APACHE_BODY_LIMIT`) are 1 GiB. The 4 GiB + 1 arithmetic stays proven by the discarding fake server.

## 4. Expected differences

What each server is expected to answer, from its documentation or source. "known" was seen in the `webdav-remote` runs, "docs" is documented, "guess" is to be confirmed. Task 2 replaces every "guess" with the captured answer and writes the result into section 13 before any fix is made.

| Behavior | rclone | Apache `mod_dav_fs` | nginx `dav` + `dav-ext` | Nextcloud | Client today |
|---|---|---|---|---|---|
| `href` form | path, encoded (known) | path, encoded (guess) | path, encoded (guess) | path, encoded except `( ) : @` and some others (guess, Sabre `encodePath`) | decoded by segments (WD5.3) |
| Folder `href` | trailing `/` (known) | trailing `/` (guess) | trailing `/` (guess) | trailing `/` (guess) | trailing empty segment ignored |
| `PROPFIND` on a folder without `/` | 207 (known) | 207 or 301 to `…/` (guess, `mod_dir`) | 207 or 301 (guess) | 207 (guess) | 301 with slash followed once (D4 makes it robust) |
| `MKCOL` on an existing folder | 201 (known) | 405 (docs, RFC 4918) | 405 (guess) | 405 (guess) | `stat` first (WD6.1) |
| `MKCOL` without `/` | accepted (known) | accepted (guess) | 409 (guess) | accepted (guess) | always sends `/` |
| `MOVE` onto existing, `Overwrite: F` | 412 (guess) | 412 (docs) | 412 (guess) | 412 (guess) | 412 mapped; D3 checks first |
| `DELETE` folder without `/` | 204 (known) | 204 (guess) | 409 (guess) | 204 (guess) | 409 retried with `/`; slash redirect followed |
| `getcontentlength` on folders | absent (guess) | absent (guess) | absent (guess) | absent (guess) | folder size is null |
| `getcontentlength` on files | present (known) | present (guess) | present (guess) | present (guess) | `HEAD` fallback |
| Partial file after a cut `PUT` | possible (guess) | none, writes a temp file (guess) | none, temp file then rename (docs) | none, `.part` file (docs) | not cleaned up after a network error (WD7.5) |
| Chunked `PUT` | accepted (guess) | accepted (guess) | accepted (docs, since 1.3.9) | may store an empty or short file (guess) | never sent |
| Default upload limit | none (known) | 1 GiB, `LimitRequestBody` (docs, since 2.4.54) | 1 MiB, `client_max_body_size` (docs) | 1 GiB, image `APACHE_BODY_LIMIT` (docs) | 413 mapped to "no space or too big" |
| Unicode form of names | as sent (known) | as sent (guess) | as sent (guess) | NFC (guess, see D2) | never normalizes (WD3.6) |
| Names refused | none seen (known) | none (guess) | none (guess) | `.htaccess` and configured forbidden names (guess) | generic 4xx message (WC3.11) |
| Absolute URLs in answers | no (known) | `Location` only (guess) | `Location` only (guess) | none (guess) | absolute `href` accepted |

The upload limits are not client bugs; the CI configurations raise them (section 9) and the table tells users which setting to change (WC1.7).

## 5. Client fixes

Each fix has a switch in `FakeWebDavServer` that mimics the server and a test in `webdav_compat_fake_test.dart` that fails without the fix (WC8.1).

| Fix | Fake switch | Test |
|---|---|---|
| D3 destination check | `ignoreOverwrite`: `MOVE` replaces an existing destination even with `Overwrite: F` | rename onto an existing file and an existing folder throws `StorageAlreadyExists`, the destination is unchanged, and no `MOVE` was recorded |
| D4 slash redirect | `slashRedirectEncoding(lowerHex \| keepReserved)`: the 301 `Location` is encoded in another style | `stat` and `delete` of folders with awkward names follow the redirect once |
| D2 positional self (if taken) | `normalizeNames(map)`: stores and lists names through a fixed map (for example `e\u0301` to `é`), since the fake has no Unicode library | `stat` and `list` of an NFD path work; `list` returns the NFC name; a rewritten base path still throws (WD5.5) |
| Found in task 2 | one switch per finding | one test per finding |

Section 13 lists every finding of task 2 with the fix or the reason there is none.

## 6. Captured answers (`tool/webdav_capture.dart`)

### 6.1 Requests

The tool takes the same environment variables as the server test (section 7.1), makes a fresh folder `cap-<random>` under the base path, and sends raw `dart:io` requests with the same headers and `PROPFIND` body as `WebDavStorage`:

| Case | Request | Saved |
|---|---|---|
| `list` | `PROPFIND` `Depth: 1` on a folder with a file, a subfolder, an awkward-name file, an empty file and an NFD-name file | status, body |
| `stat-folder-slash`, `stat-folder-noslash` | `PROPFIND` `Depth: 0` on the subfolder with and without `/` | status, `Location`, body |
| `stat-file`, `stat-missing` | `PROPFIND` `Depth: 0` | status, body |
| `mkcol-exists`, `mkcol-noslash`, `mkcol-noparent` | `MKCOL` | status |
| `move-exists-file`, `move-exists-folder` | `MOVE`, `Overwrite: F`, onto an existing target | status, whether the target changed |
| `move-folder-noslash` | `MOVE` of a folder without `/` on both URLs | status |
| `delete-folder-noslash` | `DELETE` without `/` | status, `Location` |
| `put-chunked` | `PUT` of 1 MiB with `Transfer-Encoding: chunked` | status, size stored |
| `put-noparent` | `PUT` into a missing folder | status |
| `get-folder` | `GET` on a folder | status |
| `head-file` | `HEAD` | status, `Content-Length` |
| `options` | `OPTIONS` on the base path | status, `DAV`, `Allow` |

It also saves `summary.json` (case to status and the notes above) and the server version the start script printed.

### 6.2 Redaction

Before writing, the tool replaces the origin with `{origin}`, the base path with `{base}`, the folder name with `{cap}`, and the user name with `{user}`. It writes no request headers at all, so no `Authorization`. Dates stay as they are (their format is what the parser test needs). `webdav_answers_test.dart` scans every saved file for `Authorization`, `Basic `, the CI ports and `127.0.0.1` and fails if it finds one (WC7.2).

### 6.3 Parser test

For each server folder, `webdav_answers_test.dart` substitutes the placeholders back with a fixed test origin and runs `parseMultiStatus` and the self and child rules of `list` and `stat` (moved into a small function if they are not already reachable), and checks the expected entries: names, types, sizes of files, null folder sizes. This runs in the `check` job without any server.

## 7. Server test (`webdav_server_test.dart`)

### 7.1 Variables

| Variable | Meaning |
|---|---|
| `WEBDAV_TEST_SERVER` | `rclone`, `apache`, `nginx`, `nextcloud`, or a free name for a manual run |
| `WEBDAV_TEST_URL`, `WEBDAV_TEST_USER`, `WEBDAV_TEST_PASSWORD` | as today |
| `WEBDAV_TEST_CA` | as today; unset means `test/fixtures/webdav/ca.pem` |
| `WEBDAV_TEST_PLAIN_HTTP` | `1` for an `http://` URL; the test uses `DavTrust.plainHttp(origin)` |
| `WEBDAV_TEST_SYSTEM_TRUST` | `1` for a manual run against a server with a public certificate; no `clientFactory` |
| `WEBDAV_TEST_LEGACY_URL` | optional second URL (Nextcloud `remote.php/webdav/`) for WC3.8 |

As today, the file skips when `WEBDAV_TEST_URL` is unset and fails when it is set and the server does not answer.

### 7.2 Server profiles (`server_profiles.dart`)

```dart
final class ServerProfile {
  const ServerProfile({this.storesNamesAsNfc = false, this.reason = ''});
  final bool storesNamesAsNfc;   // WC3.2
  final String reason;           // the same words as the compatibility table row
}
const Map<String, ServerProfile> serverProfiles = <String, ServerProfile>{ /* filled by task 2 */ };
```

An unknown server name gets the default profile, so a manual run expects the strictest behavior. A field is added only for a difference the client cannot hide and that the table documents (WC2.3).

### 7.3 Groups

1. `remoteStorageContract` on fresh base folders.
2. `testRemoteStorage` passes, leaves nothing.
3. Awkward names at every level (the existing list plus `cafe\u0301`), with the expected listed name from the profile.
4. Remote layout: `.partial-2025-01-15_08-00-00_laptop/` with two files and a subfolder, renamed to the snapshot name, listed, sizes checked, deleted; `.save-sync-test-<hex>` folder created and deleted (WC3.10).
5. D3 on a real server: rename onto an existing file and folder is refused, target unchanged.
6. Dropped connections through `CuttingProxy` (section 8).
7. Legacy URL, when set.
8. Wrong password, last (WC2.5).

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

Each accepted socket gets its own upstream socket, and bytes are piped both ways with back-pressure (`pause` when the other side's `flush` is pending). When the count passes the limit, both sockets are destroyed. Counting starts per connection; the test arms the cut, makes one storage with a fresh `HttpClient` (no pooled connection) and sends one request.

The client URL points at the proxy port. For HTTPS the certificate is for `127.0.0.1`, so it validates on any port. For Nextcloud the plain HTTP trust is for the proxy origin. The proxy forwards bytes, so Nextcloud sees `Host: 127.0.0.1:<proxy port>`; its `trusted_domains` check is expected to ignore the port (to confirm in task 1). If it does not, `start.sh` adds a trusted domain for the proxy port and the test uses a fixed proxy port.

Tests (WC4): cut a 32 MiB `PUT` after 16 MiB upstream; cut a 32 MiB `GET` after 16 MiB downstream. Both end in `StorageNetworkError` within the `putReply` and `downloadStall` limits, set to 30 s for these tests. Then a direct upload of the same path succeeds and `stat` shows 32 MiB. Whether a partial file was left after the cut is read with `stat` before the repair and printed for the table, not asserted.

## 9. Server setup

### 9.1 `start.sh <server>` and `stop.sh <server>`

Makes a random password, starts the server, waits up to 120 s (Nextcloud installs on first start) for a `PROPFIND` `Depth: 0` to answer 207, prints the server version, and writes the variables of 7.1 to `$GITHUB_ENV` when it is set, or prints `export` lines otherwise. On a timeout it prints the server log and exits non-zero (WC1.6). The password goes to `::add-mask::` first when running on Actions.

### 9.2 Apache (`tool/webdav-servers/apache/`)

- Image: `debian:bookworm-slim@sha256:<digest>`, `apache2` and `apache2-utils`. Modules `dav`, `dav_fs`, `ssl`, `auth_basic`, `authn_file`.
- `Listen 127.0.0.1:8444`, TLS with `server.pem` and `server.key` mounted read-only.
- `<Location /dav/>`: `Dav On`, `AuthType Basic`, `AuthUserFile /run/dav.htpasswd`, `Require valid-user`. `DavLockDB /var/lock/apache2/DavLock`.
- `LimitRequestBody 0` (the default 1 GiB refuses large saves; WC1.7).
- The entry point writes the password file with `htpasswd -b -m` (APR MD5). bcrypt is checked on every request and would slow 10,000 requests; this is a throwaway test server.

### 9.3 nginx (`tool/webdav-servers/nginx/`)

- Image: same base, `nginx-light` and `libnginx-mod-http-dav-ext`.
- `listen 127.0.0.1:8445 ssl`, same certificate.
- `location /dav/`: `root /srv`, `dav_methods PUT DELETE MKCOL COPY MOVE`, `dav_ext_methods PROPFIND OPTIONS`, `create_full_put_path off` (on would make a `PUT` into a missing folder succeed and break the contract test "upload into a missing folder throws `StorageNotFound`"), `dav_access user:rw`, `client_max_body_size 0` (default 1 MiB; WC1.7), `client_body_temp_path /srv/.tmp` on the same file system, `auth_basic` with a file written by `openssl passwd -apr1`.
- `/srv/.tmp` is outside `/srv/dav/`, so it never shows in a listing.

### 9.4 Nextcloud (`tool/webdav-servers/nextcloud/`)

- `IMAGE` holds `nextcloud:<major>-apache@sha256:<digest>`, chosen in task 1 as the newest major at that time.
- Environment: `SQLITE_DATABASE=nextcloud`, `NEXTCLOUD_ADMIN_USER=test`, `NEXTCLOUD_ADMIN_PASSWORD=<random>`, `NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1`, `APACHE_BODY_LIMIT=0` (default 1 GiB; WC1.7).
- `setup.sh`, after `occ status` says installed: `occ config:system:set auth.bruteforce.protection.enabled --type=boolean --value=false` (WC2.5), and `occ app:disable` for apps that only slow the first requests (`firstrunwizard`, `dashboard`, and others listed in the file).
- The random password is hex; if the image's password policy refuses it, the script adds characters the policy wants. The policy's breached-password check calls an outside service; the script turns it off so the setup does not depend on it.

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
        diff -ru test/fixtures/webdav/answers/${{ matrix.server }} "$RUNNER_TEMP/answers/${{ matrix.server }}" || true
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

### 11.2 Table shape

| Server | Version | Tested | Server URL | Settings to change | Differences and how the app handles them |
|---|---|---|---|---|---|
| rclone serve webdav | 1.68.2 | CI | `https://host:port/` | none | answers 201 to `MKCOL` of an existing folder: the app checks first |
| Apache httpd `mod_dav_fs` | from task 1 | CI | `https://host/<location>/` | `LimitRequestBody 0` (default 1 GiB) | from task 2 |
| nginx `dav` + `dav-ext` | from task 1 | CI | `https://host/<location>/` | `client_max_body_size 0` (default 1 MiB), `create_full_put_path off`, `dav-ext` module for `PROPFIND` | from task 2 |
| Nextcloud | from task 1 | CI (plain HTTP) | `https://host/remote.php/dav/files/<user-id>/` | upload limits of the web server (`APACHE_BODY_LIMIT` in the Docker image) | from task 2 |
| ownCloud | — | by hand | `https://host/remote.php/dav/files/<user>/` | — | not checked yet |
| Synology DSM | — | by hand | `https://host:5006/<shared folder>/` | WebDAV Server package, HTTPS port | not checked yet |

A second table holds the observations of WC6.4 per server.

### 11.3 `docs/manual-tests/webdav-compat.md`

For ownCloud and Synology (and any other server): enable WebDAV, create a user and a test folder, then on a Linux machine with this repository run

```
WEBDAV_TEST_SERVER=synology WEBDAV_TEST_URL=https://nas.local:5006/saves/ \
WEBDAV_TEST_USER=… WEBDAV_TEST_PASSWORD=… WEBDAV_TEST_SYSTEM_TRUST=1 RUN_LARGE=1 \
  flutter test test/adapters/webdav_server_test.dart test/adapters/webdav_large_test.dart
dart run tool/webdav_capture.dart --out test/fixtures/webdav/answers/synology
```

For a self-signed server, set `WEBDAV_TEST_CA` to its certificate instead of `WEBDAV_TEST_SYSTEM_TRUST`. Then fill the row: version, date, app commit, results, and commit the captures after checking them for secrets. The large test needs 2.5 GiB free on the server.

## 12. Open points and risks

1. **Everything in section 4 marked "guess"** is unconfirmed until task 2. The fixes D2 and the WC3.11 message depend on it.
2. **No containers in the authoring sandbox.** Docker is not available there, so tasks 1, 2 and 6 run only on the runner. Task 1 checks the images and the start script on the first CI run before the tests are written against them.
3. **Nextcloud start time.** First start installs the database, which can take a minute or more on the runner. The 120 s wait in `start.sh` may need raising.
4. **Nextcloud and `.part` names.** Nextcloud treats names ending in `.part` specially. Snapshot files keep the game's names, so a save file named `*.part` might be refused or hidden. Task 2 adds such a name to the capture; the answer goes into the table.
5. **`putReply`**, open from webdav-remote design 11 point 4, is measured on every CI server (WC5.2). Synology stays unmeasured until someone runs the manual steps.
6. **500 as transient**, open from webdav-remote design 7.1, is kept unless a run shows a permanent 500 (WC3.12).
7. **Reverse proxies.** No CI server runs behind one. The WD5.5 error stays the only handling, as webdav-remote design 6.1 decided; no per-product rule is added (D6).
8. **The Debian packages** inside the pinned base image can change only when the digest changes, which is a commit. The versions the job prints go into the table.

## 13. Results of the build

Filled in by tasks 2 and 8: the confirmed answers of section 4, every finding with its fix, the measured `putReply` times, the large-file results per server, and the CI run that passed.
