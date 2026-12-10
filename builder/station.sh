#!/bin/sh
# Manage isolated per-user Comma stations as containers.
#   station.sh add <name> --token <token> [--distro debian|ubuntu|fedora|alpine|arch] [--shared]
#              [--code-server PORT] [--proxy-domain DOMAIN] [--cpus 2] [--memory 4g] [--origin URL] [--host-network]
#   station.sh list | logs <name> | shell <name> | rm <name> [--purge]
# Each station gets a private volume (comma-station-<name>). --shared mounts the
# comma-station-shared volume at /srv/shared for all stations that ask for it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
docker=${DOCKER:-docker}
die() { echo "Error: $*" >&2; exit 1; }
valid_name() { printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{0,30}$' || die "name must be lowercase letters, digits, dashes"; }
base_for() {
  case "$1" in
    ubuntu) echo ubuntu:24.04 ;; debian) echo debian:12 ;; fedora) echo fedora:41 ;;
    alpine) echo alpine:3.20 ;; arch) echo archlinux:latest ;; *) die "unknown distro: $1" ;;
  esac
}
origin_default() {
  [ -f "$here/../.env" ] && v=$(sed -n "s/^COMMA_API_URL=['\"]\{0,1\}\([^'\"]*\).*/\1/p" "$here/../.env" | tail -n1) && [ -n "$v" ] && { echo "$v"; return; }
  echo http://localhost:8081
}

cmd=${1:-}; [ $# -gt 0 ] && shift
case "$cmd" in
add)
  name=${1:-}; [ -n "$name" ] || die "missing name"; shift; valid_name "$name"
  token=""; distro=debian; shared=""; cpus=2; memory=4g; origin=$(origin_default); hostnet=""; csport=""; pdomain=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --token) token=$2; shift 2 ;; --distro) distro=$2; shift 2 ;; --shared) shared=yes; shift ;;
      --cpus) cpus=$2; shift 2 ;; --memory) memory=$2; shift 2 ;; --origin) origin=$2; shift 2 ;;
      --host-network) hostnet=yes; shift ;;
      --code-server) csport=$2; shift 2 ;; --proxy-domain) pdomain=$2; shift 2 ;; *) die "unknown option: $1" ;;
    esac
  done
  [ -n "$token" ] || $docker volume inspect "comma-station-$name" >/dev/null 2>&1 || die "missing --token (Settings > Devices > Add device; copy the token from the command)"
  case "$origin" in *localhost*|*127.0.0.1*) hostnet=yes ;; esac
  cs=0; [ -n "$csport" ] && cs=1
  image="comma-station:$distro"; [ "$cs" = 1 ] && image="$image-code"
  $docker build -q --build-arg BASE="$(base_for "$distro")" \
    --build-arg WITH_CODE_SERVER="$cs" -t "$image" "$here/station"
  set -- run -d --name "comma-station-$name" --hostname "$name" --restart unless-stopped \
    --label comma.station=1 --cpus "$cpus" --memory "$memory" \
    -e COMMA_ORIGIN="$origin" -e COMMA_STATION_TOKEN="$token" \
    -v "comma-station-$name:/home/station"
  [ -n "$shared" ] && set -- "$@" -v comma-station-shared:/srv/shared
  if [ -n "$csport" ]; then
    printf '%s' "$csport" | grep -Eq '^[0-9]{2,5}$' || die "--code-server needs a port number"
    cspass=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
    set -- "$@" -e CODE_SERVER_PORT="$csport" -e CODE_SERVER_PASSWORD="$cspass"
    # Local mode: *.localhost resolves to this machine in browsers, no DNS needed.
    [ -n "$pdomain" ] || { [ -n "$hostnet" ] && pdomain=localhost; }
    if [ -n "$pdomain" ]; then
      printf '%s' "$pdomain" | grep -Eq '^[a-z0-9.-]+$' || die "invalid --proxy-domain"
      # Browsers send the port in Host for localhost, so the pattern includes it.
      pd="{{port}}-$name.$pdomain"; [ "$pdomain" = localhost ] && pd="$pd:$csport"
      set -- "$@" -e CODE_SERVER_PROXY_DOMAIN="$pd"
    fi
    if [ -n "$hostnet" ]; then set -- "$@" -e CODE_SERVER_BIND=127.0.0.1
    else set -- "$@" -p "127.0.0.1:$csport:$csport"; fi
  fi
  [ -n "$hostnet" ] && set -- "$@" --network host
  $docker "$@" "$image" >/dev/null
  [ -n "$shared" ] && $docker exec -u 0 "comma-station-$name" chown station /srv/shared 2>/dev/null || true
  if [ -n "$pdomain" ]; then
    if [ "$pdomain" = localhost ]; then echo "Dev servers: http://<port>-$name.localhost:$csport (example: http://3000-$name.localhost:$csport)"
    else echo "Dev servers: https://<port>-$name.$pdomain. Point DNS *.$pdomain and your reverse proxy for *-$name.$pdomain to 127.0.0.1:$csport."; fi
  fi
  [ -n "$csport" ] && echo "code-server: http://localhost:$csport  password: $cspass (also in ~/.config/code-server/config.yaml)"
  echo "Started comma-station-$name. Follow enrollment with: $0 logs $name"
  ;;
list) $docker ps -a --filter label=comma.station=1 --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' ;;
logs) $docker logs -f "comma-station-${1:?name}" ;;
shell) $docker exec -it "comma-station-${1:?name}" bash 2>/dev/null || $docker exec -it "comma-station-$1" sh ;;
rm)
  name=${1:?name}; $docker rm -f "comma-station-$name" >/dev/null
  [ "${2:-}" = --purge ] && $docker volume rm "comma-station-$name" >/dev/null
  echo "Removed comma-station-$name" ;;
*) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
