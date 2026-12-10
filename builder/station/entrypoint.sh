#!/bin/sh
# Enrolls once with COMMA_STATION_TOKEN, then runs the station in the foreground.
set -eu
data="${COMMA_STATION_DATA:-$HOME/.comma-station}"
export COMMA_STATION_DATA="$data"
bin="$data/app/bin/comma-station"
if [ ! -f "$data/.enrolled" ]; then
  : "${COMMA_ORIGIN:?Set COMMA_ORIGIN to the Comma API URL}"
  : "${COMMA_STATION_TOKEN:?Set COMMA_STATION_TOKEN from Settings > Devices > Add device}"
  inst=$(mktemp)
  trap 'rm -f "$inst"' EXIT
  curl -fsSL --retry 3 "${COMMA_ORIGIN%/}/stations/install.sh" -o "$inst"
  sh "$inst" "$COMMA_STATION_TOKEN"
  rm -f "$inst"
  trap - EXIT
  [ -x "$bin" ] || { echo "Station binary missing after enrollment: $bin" >&2; exit 1; }
  touch "$data/.enrolled"
fi
# The installer starts a background copy when no service manager exists. Stop it.
if [ -f "$data/station.pid" ]; then
  kill "$(cat "$data/station.pid")" 2>/dev/null || true
  sleep 2
  rm -f "$data/station.pid"
fi
# Workspace Drive at ~/Drive, both ways (see drive-sync.sh). The controller
# registers this node's key in the Workspace's Drive network, then creates
# ~/.synch/registered.
if [ -n "${SYNCH_DOMAIN:-}" ] && command -v synch >/dev/null; then
  sd=$HOME/.synch
  mkdir -p "$sd" "$HOME/Drive"
  printf '%s\n' "$SYNCH_ANCHOR" > "$sd/anchor.key.tmp" && mv "$sd/anchor.key.tmp" "$sd/anchor.key"
  if [ ! -s "$sd/init.out" ]; then
    synch --data-dir "$sd/node" init --domain "$SYNCH_DOMAIN" > "$sd/init.out.tmp" && mv "$sd/init.out.tmp" "$sd/init.out"
  fi
  awk '/^device key:/ {print $3}' "$sd/init.out" > "$sd/nk.tmp"
  [ -s "$sd/nk.tmp" ] && mv "$sd/nk.tmp" "$sd/nk" || rm -f "$sd/nk.tmp"
  /bin/sh /usr/local/bin/drive-sync >> "$sd/drive.log" 2>&1 &
fi
# Optional code-server on CODE_SERVER_PORT. The password lives only in
# ~/.config/code-server/config.yaml, so the user and agents read one source.
if [ -n "${CODE_SERVER_PORT:-}" ] && command -v code-server >/dev/null; then
  cfg="$HOME/.config/code-server/config.yaml"
  pw=""
  [ -f "$cfg" ] && pw=$(awk '/^password:[[:space:]]*/ {sub(/^password:[[:space:]]*/, ""); print; exit}' "$cfg")
  [ -n "$pw" ] || pw="${CODE_SERVER_PASSWORD:?Set CODE_SERVER_PASSWORD}"
  mkdir -p "$HOME/.config/code-server"
  umask 077
  printf 'bind-addr: %s:%s\nauth: password\npassword: %s\ncert: false\n' \
    "${CODE_SERVER_BIND:-0.0.0.0}" "$CODE_SERVER_PORT" "$pw" > "$cfg.tmp"
  # Dev servers open at <port>-<station>.<domain>, behind the same password.
  [ -n "${CODE_SERVER_PROXY_DOMAIN:-}" ] && printf 'proxy-domain: "%s"\n' "$CODE_SERVER_PROXY_DOMAIN" >> "$cfg.tmp"
  chmod 600 "$cfg.tmp"; mv "$cfg.tmp" "$cfg"; umask 022
  unset CODE_SERVER_PASSWORD pw
  dir=$HOME
  code-server --disable-telemetry "$dir" >> "$HOME/code-server.log" 2>&1 &
fi
exec "$bin" start
