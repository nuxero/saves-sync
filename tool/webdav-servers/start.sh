#!/usr/bin/env bash
# Starts a WebDAV server for the tests and exports the test variables
# (spec webdav-compat, design 9.1).
#
#   tool/webdav-servers/start.sh rclone|apache|nginx|nextcloud
#
# On GitHub Actions the variables go to $GITHUB_ENV; elsewhere the script
# prints `export` lines. Chain the tests on a successful start, or a failed
# start leaves the variables of an earlier server in place for them:
#
#   vars="$(tool/webdav-servers/start.sh apache)" && eval "$vars" \
#     && flutter test test/adapters/webdav_server_test.dart
# Needs Docker for apache, nginx and nextcloud, and curl.
# Stop the server with tool/webdav-servers/stop.sh.
set -euo pipefail
server="${1:?usage: start.sh rclone|apache|nginx|nextcloud}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
state="${WEBDAV_SERVER_STATE:-${RUNNER_TEMP:-/tmp}/webdav-servers}"
mkdir -p "$state"
certs="$repo/test/fixtures/webdav"

pw="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$pw"; fi

emit() {
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "$1=$2" >> "$GITHUB_ENV"
  else
    printf "export %s='%s'\n" "$1" "$2"
  fi
}
log() { echo "$@" >&2; }
# Every probe has its own limit, so a server that accepts and never answers
# cannot hold the loop.
probe() { curl -s --connect-timeout 5 --max-time 10 "$@"; }

container="save-sync-webdav-$server"
plain=0
legacy=""
case "$server" in
  rclone)
    bin="${WEBDAV_RCLONE_BIN:-}"
    if [ -z "$bin" ]; then
      rel="${WEBDAV_RCLONE_RELEASE:-1.68.2}"
      # About 25 MB: 30 s to connect, 5 minutes in total.
      curl -fsSL --connect-timeout 30 --max-time 300 -o "$state/rclone.zip" "https://downloads.rclone.org/v${rel}/rclone-v${rel}-linux-amd64.zip"
      (cd "$state" && unzip -qo rclone.zip)
      bin="$state/rclone-v${rel}-linux-amd64/rclone"
    fi
    mkdir -p "$state/rclone-data"
    nohup "$bin" serve webdav "$state/rclone-data" --addr 127.0.0.1:8443 \
      --cert "$certs/server.pem" --key "$certs/server.key" \
      --user test --pass "$pw" > "$state/rclone.log" 2>&1 &
    echo $! > "$state/rclone.pid"
    url="https://127.0.0.1:8443/"
    version="$("$bin" version | head -1)"
    ;;
  apache|nginx)
    docker rm -f "$container" >/dev/null 2>&1 || true
    docker build -q -t "$container" "$here/$server" >&2
    docker run -d --name "$container" --network host \
      -e WEBDAV_PASSWORD="$pw" -v "$certs:/certs:ro" "$container" >/dev/null
    if [ "$server" = apache ]; then
      url="https://127.0.0.1:8444/dav/"
      version="$(docker exec "$container" apache2 -v | head -1 | sed 's/^Server version: //'), mod_dav_fs"
    else
      url="https://127.0.0.1:8445/dav/"
      version="$(docker exec "$container" nginx -v 2>&1 | sed 's/^nginx version: //'), dav-ext $(docker exec "$container" dpkg-query -W -f '${Version}' libnginx-mod-http-dav-ext)"
    fi
    ;;
  nextcloud)
    docker rm -f "$container" >/dev/null 2>&1 || true
    image="$(tr -d ' \n' < "$here/nextcloud/IMAGE")"
    docker run -d --name "$container" -p 127.0.0.1:8446:80 \
      -e SQLITE_DATABASE=nextcloud \
      -e NEXTCLOUD_ADMIN_USER=test -e NEXTCLOUD_ADMIN_PASSWORD="$pw" \
      -e NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1 \
      -e APACHE_BODY_LIMIT=0 \
      "$image" >/dev/null
    log "waiting for the Nextcloud install"
    ok=0
    end=$((SECONDS + 300))
    while [ "$SECONDS" -lt "$end" ]; do
      if timeout 20 docker exec -u www-data "$container" php /var/www/html/occ status --output=json 2>/dev/null | grep -q '"installed":true'; then ok=1; break; fi
      sleep 2
    done
    if [ "$ok" != 1 ]; then docker logs "$container" 2>&1 | tail -100 >&2; exit 1; fi
    docker cp "$here/nextcloud/setup.sh" "$container:/tmp/setup.sh"
    docker exec -u www-data "$container" sh /tmp/setup.sh >&2
    url="http://127.0.0.1:8446/remote.php/dav/files/test/"
    legacy="http://127.0.0.1:8446/remote.php/webdav/"
    plain=1
    version="Nextcloud $(timeout 20 docker exec -u www-data "$container" php /var/www/html/occ status --output=json | sed -n 's/.*"versionstring":"\([^"]*\)".*/\1/p')"
    ;;
  *)
    log "unknown server: $server"; exit 64;;
esac

code=000
end=$((SECONDS + 120))
while [ "$SECONDS" -lt "$end" ]; do
  code="$(probe -o /dev/null -w '%{http_code}' --cacert "$certs/ca.pem" -u "test:$pw" -X PROPFIND -H 'Depth: 0' "$url" || true)"
  [ "$code" = 207 ] && break
  sleep 1
done
if [ "$code" != 207 ]; then
  log "$server did not answer 207 at $url (last status $code)"
  "$here/stop.sh" "$server" --log >&2
  exit 1
fi
log "$server is up: $version"

emit WEBDAV_TEST_SERVER "$server"
emit WEBDAV_TEST_URL "$url"
emit WEBDAV_TEST_USER test
emit WEBDAV_TEST_PASSWORD "$pw"
emit WEBDAV_TEST_SERVER_VERSION "$version"
# Always set, so values from a server started earlier in the same shell do
# not carry over.
emit WEBDAV_TEST_PLAIN_HTTP "$plain"
if [ -n "$legacy" ]; then
  emit WEBDAV_TEST_LEGACY_URL "$legacy"
elif [ -z "${GITHUB_ENV:-}" ]; then
  # An empty value would count as set; remove it instead.
  echo "unset WEBDAV_TEST_LEGACY_URL"
fi
