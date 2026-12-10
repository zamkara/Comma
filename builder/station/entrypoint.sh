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
# Optional code-server on CODE_SERVER_PORT. The password lives only in
# ~/.config/code-server/config.yaml, so the user and agents read one source.
if [ -n "${CODE_SERVER_PORT:-}" ] && command -v code-server >/dev/null; then
  : "${CODE_SERVER_PASSWORD:?Set CODE_SERVER_PASSWORD}"
  mkdir -p "$HOME/.config/code-server"
  umask 077
  printf 'bind-addr: %s:%s\nauth: password\npassword: %s\ncert: false\n' \
    "${CODE_SERVER_BIND:-0.0.0.0}" "$CODE_SERVER_PORT" "$CODE_SERVER_PASSWORD" > "$HOME/.config/code-server/config.yaml"
  # Dev servers open at <port>-<station>.<domain>, behind the same password.
  [ -n "${CODE_SERVER_PROXY_DOMAIN:-}" ] && printf 'proxy-domain: "%s"\n' "$CODE_SERVER_PROXY_DOMAIN" >> "$HOME/.config/code-server/config.yaml"
  chmod 600 "$HOME/.config/code-server/config.yaml"; umask 022
  unset CODE_SERVER_PASSWORD
  dir=$HOME; [ -d /srv/shared ] && dir=/srv/shared
  code-server --disable-telemetry "$dir" >> "$HOME/code-server.log" 2>&1 &
fi
exec "$bin" start
