#!/bin/sh
# Manage isolated per-user Comma stations as containers.
#   station.sh add <name> [--token <token>] [--distro debian|ubuntu|fedora|alpine|arch] [--shared]
#              [--code-server PORT] [--proxy-domain DOMAIN] [--cpus 2] [--memory 4g] [--pids 512]
#              [--disk 20G] [--origin URL] [--host-network]
#   station.sh up <name> | up-all | list | logs <name> | shell <name> | rm <name> [--purge]
#   station.sh quota-check
# Runs rootless with Podman (DOCKER overrides the CLI). CPU, memory and process
# limits are enforced by cgroups. --disk is a soft quota on the home volume:
# `quota-check` (run every minute by the station manager) warns at 90% and stops
# a station above its quota; raise it with `add <name> --disk <size>` and `up`.
# --shared mounts one shared volume at /srv/shared (soft quota SHARED_DISK).
# Options are kept in STATIONS_DIR/<name>.conf; `up` recreates a station from it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
docker=${DOCKER:-podman}
STATIONS_DIR=${STATIONS_DIR:-$(cd "$here/.." && pwd)/stations}
SHARED_DISK=${SHARED_DISK:-20G}
die() { echo "Error: $*" >&2; exit 1; }
valid_name() { printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{0,30}$' || die "name must be lowercase letters, digits, dashes"; }
base_for() {
  case "$1" in
    ubuntu) echo ubuntu:24.04 ;; debian) echo debian:12 ;; fedora) echo fedora:41 ;;
    alpine) echo alpine:3.20 ;; arch) echo archlinux:latest ;; *) die "unknown distro: $1" ;;
  esac
}
origin_default() {
  [ -n "${COMMA_API_URL:-}" ] && { echo "$COMMA_API_URL"; return; }
  [ -f "$here/../.env" ] && v=$(sed -n "s/^COMMA_API_URL=['\"]\{0,1\}\([^'\"]*\).*/\1/p" "$here/../.env" | tail -n1) && [ -n "$v" ] && { echo "$v"; return; }
  echo http://localhost:8081
}

# to_kb <size>: 20G / 512M / 1T / 100K / plain KB -> KB
to_kb() {
  v="$1"
  case "$v" in *[TtGgMmKk][Bb]) v=${v%?} ;; esac
  case "$v" in
    *[Tt]) echo $(( ${v%?} * 1024 * 1024 * 1024 )) ;; *[Gg]) echo $(( ${v%?} * 1024 * 1024 )) ;;
    *[Mm]) echo $(( ${v%?} * 1024 )) ;; *[Kk]) echo "${v%?}" ;; *) echo "$v" ;;
  esac
}
used_kb() { $docker exec "$1" du -sxk "$2" 2>/dev/null | cut -f1; }

check_conf_val() {
  case "$2" in *"'"* | *"
"*) die "$1 cannot contain a single quote or newline" ;; esac
}

save_conf() {
  check_conf_val distro "$distro"; check_conf_val shared "$shared"
  check_conf_val cpus "$cpus"; check_conf_val memory "$memory"
  check_conf_val pids "$pids"; check_conf_val disk "$disk"
  check_conf_val origin "$origin"; check_conf_val hostnet "$hostnet"
  check_conf_val csport "$csport"; check_conf_val pdomain "$pdomain"
  mkdir -p "$STATIONS_DIR"
  (
    umask 077
    cat > "$STATIONS_DIR/$name.conf.tmp" <<EOF
distro='$distro'
shared='$shared'
cpus='$cpus'
memory='$memory'
pids='$pids'
disk='$disk'
origin='$origin'
hostnet='$hostnet'
csport='$csport'
pdomain='$pdomain'
EOF
    mv "$STATIONS_DIR/$name.conf.tmp" "$STATIONS_DIR/$name.conf"
  )
}

# start: runs the container from the variables above. $token is only needed
# before the first enrollment; the home disk keeps it afterwards.
start() {
  case "$origin" in *://localhost|*://localhost:*|*://localhost/*|*://127.0.0.1|*://127.0.0.1:*|*://127.0.0.1/*) hostnet=yes ;; esac
  cs=0; [ -n "$csport" ] && cs=1
  image="comma-station:$distro"; [ "$cs" = 1 ] && image="$image-code"
  $docker build -q --build-arg BASE="$(base_for "$distro")" \
    --build-arg WITH_CODE_SERVER="$cs" -t "$image" "$here/station" >/dev/null
  $docker rm -f "comma-station-$name" >/dev/null 2>&1 || true
  set -- run -d --name "comma-station-$name" --hostname "$name" --restart unless-stopped \
    --label comma.station=1 --label "comma.station.name=$name" \
    --cpus "$cpus" --memory "$memory" --memory-swap "$memory" --pids-limit "$pids" \
    -e COMMA_ORIGIN="$origin" -e COMMA_STATION_TOKEN="${token:-}" \
    -v "comma-station-$name:/home/station"
  [ -n "$shared" ] && set -- "$@" -v comma-station-shared:/srv/shared
  cspass=""
  if [ -n "$csport" ]; then
    printf '%s' "$csport" | grep -Eq '^[0-9]{2,5}$' || die "--code-server needs a port number"
    cspass=$(head -c 18 /dev/urandom | base64 | tr -d '/+=\n')
    set -- "$@" -e CODE_SERVER_PORT="$csport" -e CODE_SERVER_PASSWORD="$cspass"
    # Local mode: *.localhost resolves to this machine in browsers, no DNS needed.
    pd=$pdomain; [ -n "$pd" ] || { [ -n "$hostnet" ] && pd=localhost; }
    if [ -n "$pd" ]; then
      printf '%s' "$pd" | grep -Eq '^[a-z0-9.-]+$' || die "invalid --proxy-domain"
      # Browsers send the port in Host for localhost, so the pattern includes it.
      pat="{{port}}-$name.$pd"; [ "$pd" = localhost ] && pat="$pat:$csport"
      set -- "$@" -e CODE_SERVER_PROXY_DOMAIN="$pat"
    fi
    if [ -n "$hostnet" ]; then set -- "$@" -e CODE_SERVER_BIND=127.0.0.1
    else set -- "$@" -p "127.0.0.1:$csport:$csport"; fi
  fi
  [ -n "$hostnet" ] && set -- "$@" --network host
  $docker "$@" "$image" >/dev/null
  [ -n "$shared" ] && $docker exec -u 0 "comma-station-$name" chown station /srv/shared 2>/dev/null || true
}

load_conf() {
  [ -f "$STATIONS_DIR/$1.conf" ] || die "no station named $1 (missing $STATIONS_DIR/$1.conf)"
  name=$1; token=""
  # shellcheck disable=SC1090
  . "$STATIONS_DIR/$1.conf"
}

cmd=${1:-}; [ $# -gt 0 ] && shift
case "$cmd" in
add)
  name=${1:-}; [ -n "$name" ] || die "missing name"; shift; valid_name "$name"
  token=""; distro=debian; shared=""; cpus=2; memory=4g; pids=512; disk=20G
  origin=$(origin_default); hostnet=""; csport=""; pdomain=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --token|--distro|--cpus|--memory|--pids|--disk|--origin|--code-server|--proxy-domain)
        [ $# -ge 2 ] || die "$1 requires a value"
        case "$1" in
          --token) token=$2 ;; --distro) distro=$2 ;; --cpus) cpus=$2 ;; --memory) memory=$2 ;;
          --pids) pids=$2 ;; --disk) disk=$2 ;; --origin) origin=$2 ;; --code-server) csport=$2 ;;
          --proxy-domain) pdomain=$2 ;;
        esac
        shift 2 ;;
      --shared) shared=yes; shift ;; --host-network) hostnet=yes; shift ;;
      *) die "unknown option: $1" ;;
    esac
  done
  base_for "$distro" >/dev/null
  if [ -z "$token" ] && [ ! -f "$STATIONS_DIR/$name.conf" ] && ! $docker volume inspect "comma-station-$name" >/dev/null 2>&1; then
    die "missing --token (Settings > Devices > Add device; copy the token from the command)"
  fi
  save_conf
  start
  if [ -n "$csport" ]; then
    if [ -n "$pdomain" ]; then
      echo "Dev servers: https://<port>-$name.$pdomain. Point DNS *.$pdomain and your reverse proxy for *-$name.$pdomain to 127.0.0.1:$csport."
    elif [ -n "$hostnet" ]; then
      echo "Dev servers: http://<port>-$name.localhost:$csport (example: http://3000-$name.localhost:$csport)"
    fi
    echo "code-server: http://localhost:$csport  password: $cspass (also in ~/.config/code-server/config.yaml)"
  fi
  echo "Started comma-station-$name. Follow enrollment with: $0 logs $name"
  ;;
up) name=${1:?name}; valid_name "$name"; load_conf "$name"; start; echo "Started comma-station-$name" ;;
up-all)
  for f in "$STATIONS_DIR"/*.conf; do
    [ -f "$f" ] || continue
    n=$(basename "$f" .conf)
    ( load_conf "$n"; start; echo "Started comma-station-$n" ) || echo "Failed: $n" >&2
  done ;;
quota-check)
  # Soft quota: warn at 90%, stop above 100%. The warning file is in the home,
  # so the user and the agent see it.
  for f in "$STATIONS_DIR"/*.conf; do
    [ -f "$f" ] || continue
    ( load_conf "$(basename "$f" .conf)"
      c="comma-station-$name"
      [ "$disk" != 0 ] || exit 0
      [ "$($docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] || exit 0
      used=$(used_kb "$c" /home/station); limit=$(to_kb "$disk")
      [ -n "$used" ] || exit 0
      if [ "$used" -gt "$limit" ]; then
        $docker stop "$c" >/dev/null
        echo "Stopped $c: home uses $((used / 1024)) MB, quota $disk. Raise it: station.sh add $name --disk <size>"
      elif [ $((used * 10)) -gt $((limit * 9)) ]; then
        msg="Disk almost full: $((used / 1024)) MB of $disk. Delete files or ask the admin for more space. The station stops above the quota."
        $docker exec -e MSG="$msg" "$c" sh -c 'printf "%s\n" "$MSG" > /home/station/DISK_WARNING.txt'
      else
        $docker exec "$c" rm -f /home/station/DISK_WARNING.txt
      fi
      if [ -n "$shared" ] && [ "$SHARED_DISK" != 0 ]; then
        sused=$(used_kb "$c" /srv/shared); slimit=$(to_kb "$SHARED_DISK")
        if [ -n "$sused" ] && [ "$sused" -gt "$slimit" ]; then
          smsg="Shared disk is over its quota ($SHARED_DISK). Delete files here."
          $docker exec -e MSG="$smsg" "$c" sh -c 'printf "%s\n" "$MSG" > /srv/shared/DISK_WARNING.txt'
        fi
      fi
    ) || true
  done ;;
list) $docker ps -a --filter label=comma.station=1 --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' ;;
logs) name=${1:?name}; valid_name "$name"; $docker logs -f "comma-station-$name" ;;
shell) name=${1:?name}; valid_name "$name"; $docker exec -it "comma-station-$name" bash 2>/dev/null || $docker exec -it "comma-station-$name" sh ;;
rm)
  name=${1:?name}; valid_name "$name"; $docker rm -f "comma-station-$name" >/dev/null 2>&1 || true
  if [ "${2:-}" = --purge ]; then
    $docker volume rm "comma-station-$name" >/dev/null 2>&1 || true
    rm -f "$STATIONS_DIR/$name.conf"
  fi
  echo "Removed comma-station-$name" ;;
*) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
