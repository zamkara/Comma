#!/bin/sh
# Starts one station per Workspace from the tokens that tokens.sh mints, and
# brings every station back after a restart (loop devices do not survive a reboot).
# Limits come from STATION_CPUS, STATION_MEMORY, STATION_PIDS and STATION_DISK.
# It talks to the rootless Podman socket of the user that runs Comma, so it
# has that user's rights only, not root.
set -eu
export DOCKER="podman --remote"
st=/state
cd "$COMMA_DIR/builder"
chown 10001:10001 "$st" 2>/dev/null || true
export STATIONS_DIR="$COMMA_DIR/stations"
mkdir -p "$STATIONS_DIR"
./station.sh up-all || true

next_port() {
  p=${STATION_CODE_SERVER_PORT:-8443}
  while grep -qs "^csport='$p'" "$STATIONS_DIR"/*.conf; do p=$((p + 1)); done
  echo "$p"
}

while :; do
  for t in "$st"/*.token; do
    [ -f "$t" ] || continue
    name=$(basename "$t" .token)
    [ -f "$st/$name.enrolled" ] && { rm -f "$t"; continue; }
    # A token is used once: skip it when this one already started the station.
    [ -f "$st/$name.used" ] && [ ! "$t" -nt "$st/$name.used" ] && continue
    set -- add "$name" --token "$(cat "$t")" --cpus "${STATION_CPUS:-2}" --memory "${STATION_MEMORY:-4g}" \
      --pids "${STATION_PIDS:-512}" --disk "${STATION_DISK:-20G}"
    [ "${STATION_SHARED:-1}" = 1 ] && set -- "$@" --shared
    if [ "${STATION_CODE_SERVER:-1}" = 1 ]; then
      port=$(sed -n "s/^csport='\(.*\)'/\1/p" "$STATIONS_DIR/$name.conf" 2>/dev/null || true)
      set -- "$@" --code-server "${port:-$(next_port)}"
      [ -n "${STATION_PROXY_DOMAIN:-}" ] && set -- "$@" --proxy-domain "$STATION_PROXY_DOMAIN"
    fi
    if ./station.sh "$@" >/dev/null; then touch "$st/$name.used"; echo "Started station $name"; fi
  done
  for f in "$STATIONS_DIR"/*.conf; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .conf)
    [ -f "$st/$name.enrolled" ] && continue
    if $DOCKER exec "comma-station-$name" test -f /home/station/.comma-station/.enrolled 2>/dev/null; then
      touch "$st/$name.enrolled"; rm -f "$st/$name.token"; echo "Station $name enrolled"
    fi
  done
  ./station.sh quota-check || true
  sleep 30
done
