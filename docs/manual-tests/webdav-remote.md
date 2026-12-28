# Manual tests: webdav-remote

Automated tests cover the fake server and `rclone`. These checks need a real server and cannot run in CI. Record the server product and version, and the result of each step, in the pull request.

Use a test account and a test folder. Nothing here needs real save data.

## 1. A real server (Nextcloud or Synology)

To run the automated server tests against a real server, and to add it to the compatibility table, see `docs/manual-tests/webdav-compat.md`. The steps below check the app itself.

1. Create an app password or a test user, and an empty folder `save-sync-test`.
2. Add a WebDAV remote with the server's WebDAV address (Nextcloud: `https://<host>/remote.php/dav/files/<user>`), base path `save-sync-test`.
3. Run "Test connection". Expect every step to pass. If one fails, note the step and the message, then check the server's access log for the status it sent.
4. Push and pull a folder that holds names with spaces, `#`, `é`, a Japanese name and an emoji. Check on the server that the names are right.
5. Upload a file of about 1 GB. Watch the app's memory (Android: Settings > Apps; Linux: `ps -o rss`). It should stay flat.
6. Pull the plug (turn off Wi-Fi) in the middle of the upload. Expect a network error and, after Wi-Fi returns, a retry that works.

## 2. Wrong password

Change the password in the remote's settings to a wrong one. "Test connection" must fail at the first step with "did not accept the user name or password". Fix it and test again without restarting the app.

## 3. Certificate the system does not trust

Point the remote at a server with a self-signed certificate (for example `rclone serve webdav` with `--cert` and `--key` made with `openssl req -x509`). Since `webdav-tls` the app reports the certificate and asks whether to trust it, and does not retry. The trust checks are in `docs/manual-tests/webdav-tls.md`.

## 4. An address that moves

Use `https://<host>/dav` where the server redirects `/dav` to `/dav/` and then use an address that redirects to another host. The first must work, the second must fail with "The server moved this address" and must not send the password to the other host (check the other host's log, or use a local listener).

## 5. Quota

On a server with a small quota, upload a file larger than the quota. Record the message: "no space" if the server reads the whole body first, or "connection broke" if it closes early. Both are expected; the second is a known limit (`docs/webdav.md`).

## 6. Behind a reverse proxy

If you have one, run "Test connection" through it. A failure at "rename folder" points at a proxy that rewrites the `Destination` header.
