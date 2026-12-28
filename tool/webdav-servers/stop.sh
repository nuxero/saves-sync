#!/usr/bin/env bash
# Stops a server started by start.sh. With --log, prints its log first.
set -uo pipefail
server="${1:?usage: stop.sh rclone|apache|nginx|nextcloud [--log]}"
state="${WEBDAV_SERVER_STATE:-${RUNNER_TEMP:-/tmp}/webdav-servers}"
if [ "${2:-}" = "--log" ]; then
  if [ "$server" = rclone ]; then cat "$state/rclone.log" 2>/dev/null; else docker logs "save-sync-webdav-$server" 2>&1 | tail -200; fi
fi
if [ "$server" = rclone ]; then
  [ -f "$state/rclone.pid" ] && kill "$(cat "$state/rclone.pid")" 2>/dev/null
  rm -f "$state/rclone.pid"
else
  docker rm -f "save-sync-webdav-$server" >/dev/null 2>&1
fi
exit 0
