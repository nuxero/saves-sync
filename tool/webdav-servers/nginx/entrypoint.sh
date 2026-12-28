#!/bin/sh
# WEBDAV_PASSWORD comes from start.sh. Throwaway test server.
set -eu
printf 'test:%s\n' "$(openssl passwd -apr1 "$WEBDAV_PASSWORD")" > /tmp/dav.htpasswd
exec nginx -c /etc/save-sync/nginx.conf -g 'daemon off;'
