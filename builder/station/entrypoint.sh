#!/bin/sh
# Enrolls once with COMMA_STATION_TOKEN, then runs the station in the foreground.
set -eu
data="${COMMA_STATION_DATA:-$HOME/.comma-station}"
export COMMA_STATION_DATA="$data"
bin="$data/app/bin/comma-station"
if [ ! -f "$data/.enrolled" ]; then
  : "${COMMA_ORIGIN:?Set COMMA_ORIGIN to the Comma API URL}"
  : "${COMMA_STATION_TOKEN:?Set COMMA_STATION_TOKEN from Settings > Devices > Add device}"
  curl -fsSL --retry 3 "${COMMA_ORIGIN%/}/stations/install.sh" | sh -s -- "$COMMA_STATION_TOKEN"
  touch "$data/.enrolled"
fi
# The installer starts a background copy when no service manager exists. Stop it.
if [ -f "$data/station.pid" ]; then
  kill "$(cat "$data/station.pid")" 2>/dev/null || true
  sleep 2
  rm -f "$data/station.pid"
fi
exec "$bin" start
