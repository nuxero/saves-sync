# Manual tests: webdav-compat

The CI job `webdav-compat` covers rclone, Apache `mod_dav_fs`, nginx `dav-ext` and Nextcloud. Servers that cannot run in CI (ownCloud, Synology DSM, a Nextcloud behind HTTPS, anything else) are checked by running the same test file against them from a Linux machine with this repository and Flutter. The result goes into the compatibility table in `docs/webdav.md`.

Use a test account and an empty test folder. The tests create folders named `t-<time>-<random>` and `cap-<hex>` in the server URL's folder and try to delete them at the end. Cleanup is best effort: a folder the server refuses to delete is printed as `left on the server: …`, and a run that is stopped or crashes can leave some behind (about 64 MiB each for the cut-connection tests). Delete those by hand. The large-file test needs about 2.5 GiB free.

## 1. Prepare the server

- **Synology DSM:** install the "WebDAV Server" package, enable HTTPS (port 5006 by default), create a shared folder `saves-test` and a user with read and write access to it. Server URL: `https://<nas>:5006/saves-test/`.
- **ownCloud 10:** create a test user. Server URL: `https://<host>/remote.php/dav/files/<user>/`. With two-factor login, create an app password.
- **Nextcloud over HTTPS:** as in the `docs/webdav.md` Nextcloud section. Server URL: `https://<host>/remote.php/dav/files/<user-id>/`.

## 2. Run the tests

`WEBDAV_TEST_SERVER` selects the expectations in `test/fakes/server_profiles.dart`. For a server that has a profile, use its name: `nextcloud` for a Nextcloud over HTTPS (it refuses `*.part` names and needs `WEBDAV_TEST_LEGACY_URL=https://<host>/remote.php/webdav/`), `nginx` for nginx with `dav-ext`. Any other name, such as `synology` or `owncloud`, uses the default profile: names stored as sent, no name refused, dot names listed. When the server differs from that, the failing test shows how, and a new profile entry with a table row is the fix.

```
export WEBDAV_TEST_SERVER=synology
export WEBDAV_TEST_URL=https://nas.local:5006/saves-test/
export WEBDAV_TEST_USER=<user>
read -rs WEBDAV_TEST_PASSWORD && export WEBDAV_TEST_PASSWORD
```

Then pick exactly one trust setting:

```
# A certificate the system trusts:
unset WEBDAV_TEST_CA WEBDAV_TEST_PLAIN_HTTP; export WEBDAV_TEST_SYSTEM_TRUST=1

# A self-signed certificate (or one from a private authority):
unset WEBDAV_TEST_SYSTEM_TRUST WEBDAV_TEST_PLAIN_HTTP; export WEBDAV_TEST_CA=/path/to/server.pem

# Plain http://:
unset WEBDAV_TEST_SYSTEM_TRUST WEBDAV_TEST_CA; export WEBDAV_TEST_PLAIN_HTTP=1
```

and run:

```
RUN_LARGE=1 flutter test test/adapters/webdav_server_test.dart test/adapters/webdav_large_test.dart
```

Expect every test to pass. A test that fails names the behavior: note the test name and the message. The large test prints the upload and download time, the time the server needed after the last byte, and the memory growth. The cut-connection test prints whether the server kept a partial file.

## 3. Capture the answers

```
dart run tool/webdav_capture.dart --out "test/fixtures/webdav/answers/$WEBDAV_TEST_SERVER"   # same exported variables
flutter test test/adapters/webdav_answers_test.dart
```

The tool replaces the address with placeholders and writes no request header. Check the files before you commit them: no host name, user name or password may be in them. If `webdav_answers_test.dart` fails for the new folder, the server answers in a way the client does not read yet; open an issue with the failing test.

## 4. Fill the table

In `docs/webdav.md`, "Server compatibility": the version, "by hand" with the date and the app commit (`git rev-parse --short HEAD`), the result, and any setting you had to change. Add a column to the differences table from `summary.json` (statuses of the cases) and the printed numbers.

## 5. Through the app

When the remote screens exist (`remotes-ui`), also run "Test connection" in the app on Linux and Android against the same server, and push and pull a small save folder.
