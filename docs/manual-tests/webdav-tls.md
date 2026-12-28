# Manual tests: webdav-tls

Automated tests cover the in-process server and `rclone` on Linux. These checks need a real server on a home network, and Android, and cannot run in CI. Record the server product and version, the device, and the result of each step in the pull request.

Until `remotes-ui` exists, the trust decision cannot be made in the app. Run the steps marked "(UI)" once that spec is done; the other steps can be run with a small Dart script that calls `createWebDavStorage` with a `WebDavRemote`, as `test/adapters/webdav_tls_rclone_test.dart` does.

Use a test account and a test folder. Nothing here needs real save data.

## 1. A server with a self-signed certificate (Synology or Nextcloud)

Synology DSM uses a self-signed certificate until you set up another one. For Nextcloud on a home server, Apache's or nginx's "snakeoil" certificate does the same. Reach it by IP address (`https://192.168.x.y:5006/` on Synology), so the host name check would fail too.

1. Read the server's fingerprint (`docs/webdav.md`, "Reading a server's fingerprint").
2. Add the remote with no pin. "Test connection" must fail at the first step with "This device does not trust the server's certificate", and the error must carry a fingerprint equal to the one from step 1, the subject and the issuer. Check the server's access log: no request arrived.
3. (UI) Trust the certificate. "Test connection" must pass. Push and pull a small folder.
4. Restart the app. The remote must still work without asking again (the pin is in `config.json`, under `trustedCertificate`). Check that `config.json` holds no password.
5. Edit the remote's address to the server's host name instead of the IP (same port). Expect the pin to be dropped and the question to come back, because the origin changed.

## 2. The certificate changes

1. With the remote of section 1 pinned, renew or replace the server's certificate (Synology: Control Panel > Security > Certificate > Add > self-signed; or make a new one with `openssl req -x509`).
2. "Test connection" must fail with "The server's certificate changed since you trusted it", with both fingerprints. The first attempt right after the change may say "The connection to the server broke"; the next one must give the certificate message.
3. (UI) Trust the new certificate. "Test connection" passes.
4. (UI) Remove the pin. If the server's certificate is self-signed, the question comes back as "does not trust"; if it is from a public authority, everything works.

## 3. A plain HTTP server

`rclone serve webdav <dir> --addr 0.0.0.0:8080 --user test --pass <pw>` on a laptop, or Synology's WebDAV on port 5005.

1. Add the remote with `http://<host>:8080/`. Without the confirmation, "Test connection" must fail at the first step with "This remote uses http://", and the server must see no connection (`rclone -v` logs every request).
2. (UI) Confirm. "Test connection" passes. Push and pull a small folder.
3. Edit the port. Expect the confirmation to be asked again.
4. Turn on "redirect HTTP to HTTPS" on the server (Synology: Control Panel > Network > DSM Settings). Expect "The server only accepts https://", and no second request.

## 4. Android

Run sections 1 and 3 on an Android device on the same network. The trust code is the same `dart:io` code as on Linux, but Android has its own system trust store: a certificate that the user installed in Android's settings ("user CA") is not trusted by the app, and must be pinned like a self-signed one. Record what happens.

## 5. Logs

After the runs above, open the operation log (`operations.log` in the app data folder). Trust failures appear as `webdav.request` warnings with `trust=…`. No line may hold the fingerprint, the subject, a host name, the user name or the password.
