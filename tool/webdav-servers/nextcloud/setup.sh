#!/bin/sh
# Runs inside the Nextcloud container as www-data, after the install
# (spec webdav-compat, design 9.4).
set -eu
cd /var/www/html
# Failed logins (the wrong-password test) would otherwise slow every later
# request from 127.0.0.1 (WC2.5).
php occ config:system:set auth.bruteforce.protection.enabled --type=boolean --value=false
# Apps that only add work to the first requests.
for app in firstrunwizard dashboard recommendations activity notifications; do
  php occ app:disable "$app" >/dev/null 2>&1 || true
done
php occ status
