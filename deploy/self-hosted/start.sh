#!/bin/sh
# First start: an empty enrollment file. PCs and phones are added later with one-time codes
# (pairing-admin.mjs device …, then "Add a phone" in the desktop app), never by editing it.
set -eu
if [ ! -f "$PYGG_SYNC_ENROLLMENT_FILE" ]; then
  umask 077
  printf '{"version":1,"devices":[],"viewers":[]}\n' > "$PYGG_SYNC_ENROLLMENT_FILE"
fi
exec node /app/apps/server/src/remote/index.mjs
