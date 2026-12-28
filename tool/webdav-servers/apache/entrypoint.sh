#!/bin/sh
# WEBDAV_PASSWORD comes from start.sh. APR MD5 (-m), not bcrypt: Apache checks
# the password on every request and bcrypt would slow 10,000 requests. This is
# a throwaway test server.
set -eu
htpasswd -b -m -c /tmp/dav.htpasswd test "$WEBDAV_PASSWORD"
exec apache2 -f /etc/save-sync/httpd.conf -DFOREGROUND
