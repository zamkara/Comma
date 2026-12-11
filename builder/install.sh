#!/usr/bin/env bash
# Comma self-host installer for the zamkara/Comma GHCR images.
#
#   curl -fsSL https://raw.githubusercontent.com/zamkara/Comma/main/builder/install.sh | bash
#
# Everything runs rootless with Podman. Run as root, the script creates the
# user "comma" and continues as that user; run as a normal user, it installs
# for that user. Run it again to update: it keeps the existing .env unless you
# choose to reconfigure, then pulls the images and restarts the stack.
set -euo pipefail

if [ -n "${COMMA_CLEANUP_SELF:-}" ]; then
  trap 'rm -f "$COMMA_CLEANUP_SELF"' EXIT
fi

REPO_RAW="${COMMA_REPO_RAW:-https://raw.githubusercontent.com/zamkara/Comma/main}"
FILES=(
  compose.yaml
  builder/compose.ghcr.yaml
  selfhost/configure.py
  selfhost/entrypoint.sh
  .env.example
  builder/compose.workspaces.yaml
  builder/drive/cp.sh
  builder/drive/dp.sh
  builder/controller/controller.py
  builder/controller/comma.py
  builder/controller/podman.py
  builder/controller/synch.py
  builder/station.sh
  builder/station/Dockerfile
  builder/station/entrypoint.sh
  builder/station/drive-sync.sh
)

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }

# Prompts read from the terminal, so the script also works with `curl | bash`.
# When the script continues as the "comma" user, it inherits the terminal on fd 3.
if [ -z "${COMMA_TTY_INHERITED:-}" ]; then
  exec 3</dev/tty 2>/dev/null || die "No terminal available. Download the script and run it with bash."
fi

ask() { # ask VAR "Question" "default"
  local reply
  if [ -n "${3:-}" ]; then printf '%s [%s]: ' "$2" "$3"; else printf '%s: ' "$2"; fi
  IFS= read -r reply <&3 || true
  printf -v "$1" '%s' "${reply:-${3:-}}"
}
ask_secret() { # ask_secret VAR "Question"
  local reply
  printf '%s (hidden, Enter to skip): ' "$2"
  IFS= read -rs reply <&3 || true
  echo
  printf -v "$1" '%s' "$reply"
}
ask_required() {
  while :; do
    ask "$@"
    [ -n "${!1}" ] && return
    echo "  This value is required."
  done
}
ask_email() { # ask_email VAR: a valid address, confirmed by the user
  while :; do
    ask_required "$1" "Owner email (gets Admin access and signs in with it)"
    printf -v "$1" '%s' "$(printf '%s' "${!1}" | tr -d '[:space:]')"
    if [[ ! "${!1}" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; then
      echo "  Enter a valid email address."
      continue
    fi
    confirm "  Use ${!1}?" y && return
  done
}
confirm() { # confirm "Question" default(y|n)
  local reply hint="[y/N]"
  [ "${2:-n}" = y ] && hint="[Y/n]"
  printf '%s %s: ' "$1" "$hint"
  IFS= read -r reply <&3 || true
  reply="${reply:-${2:-n}}"
  [[ "$reply" =~ ^[Yy] ]]
}

# ---- Platform -------------------------------------------------------------
bold "Comma installer"
case "$(uname -m)" in
  x86_64 | amd64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) die "Unsupported architecture $(uname -m). Images exist for amd64 and arm64." ;;
esac
[ "$(uname -s)" = Linux ] || die "This installer supports Linux only."
info "Architecture: $ARCH (Podman pulls the matching image automatically)"

install_podman() { # install_podman [sudo]: with the system package manager
  local p="${1:-}"
  if command -v apt-get >/dev/null; then $p apt-get update && $p apt-get install -y podman docker-compose-v2 || $p apt-get install -y podman docker-compose
  elif command -v dnf >/dev/null; then $p dnf install -y podman docker-compose
  elif command -v pacman >/dev/null; then $p pacman -S --needed --noconfirm podman docker-compose
  elif command -v zypper >/dev/null; then $p zypper install -y podman docker-compose
  elif command -v apk >/dev/null; then $p apk add podman docker-cli-compose
  else die "Install Podman 4.4+ and docker-compose 2.24+ (the Compose CLI, no Docker engine), then run this script again."
  fi
}

# ---- Root: create the service user and continue as that user ----------------
if [ "$(id -u)" -eq 0 ]; then
  SVC_USER="${COMMA_USER:-comma}"
  echo
  info "Comma runs rootless. This step creates the user '$SVC_USER' and runs Comma as that user."
  confirm "Continue?" y || die "Cancelled."
  command -v podman >/dev/null && command -v docker-compose >/dev/null || install_podman
  if ! id "$SVC_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash "$SVC_USER"
    info "Created user $SVC_USER"
  fi
  # Rootless containers need subordinate ids for the user namespace.
  next_subid() {
    awk -F: 'BEGIN {m=200000} $2+0>0 && $3+0>0 {e=$2+$3; if (e>m) m=e} END {printf "%d-%d\n", m, m+65535}' "$1" 2>/dev/null || echo 200000-265535
  }
  grep -Eq "^($SVC_USER|$(id -u "$SVC_USER")):" /etc/subuid 2>/dev/null || usermod --add-subuids "$(next_subid /etc/subuid)" "$SVC_USER"
  grep -Eq "^($SVC_USER|$(id -u "$SVC_USER")):" /etc/subgid 2>/dev/null || usermod --add-subgids "$(next_subid /etc/subgid)" "$SVC_USER"
  # Lingering keeps the user's services (and so Comma) running without a login.
  loginctl enable-linger "$SVC_USER"
  uid=$(id -u "$SVC_USER")
  for _ in $(seq 1 20); do [ -d "/run/user/$uid" ] && break; sleep 1; done
  [ -d "/run/user/$uid" ] || die "The user manager of $SVC_USER did not start (systemd --user is required)."
  self=$(mktemp /tmp/comma-install.XXXXXX)
  curl -fsSL --retry 3 "$REPO_RAW/builder/install.sh" -o "$self"
  chmod 755 "$self"; chown "$SVC_USER" "$self"
  info "Continuing as $SVC_USER..."
  cd /
  exec runuser -u "$SVC_USER" -- env -i HOME="$(getent passwd "$SVC_USER" | cut -d: -f6)" USER="$SVC_USER" \
    PATH=/usr/local/bin:/usr/bin:/bin XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" COMMA_TTY_INHERITED=1 \
    COMMA_REPO_RAW="$REPO_RAW" COMMA_DIR="${COMMA_DIR:-}" COMMA_CLEANUP_SELF="$self" bash "$self"
fi

# ---- Rootless Podman -------------------------------------------------------
if ! command -v podman >/dev/null 2>&1 || ! command -v docker-compose >/dev/null 2>&1; then
  echo
  confirm "Podman or the Compose CLI is missing. Install them with sudo?" y || die "Install Podman 4.4+ and docker-compose 2.24+, then run this script again."
  install_podman sudo
fi
[ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" = true ] || die "Podman does not run rootless for $(id -un). Check /etc/subuid and /etc/subgid."
grep -Eq "^($(id -un)|$(id -u)):" /etc/subuid || die "$(id -un) has no subordinate ids in /etc/subuid. Run: sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 $(id -un)"
podman_version=$(podman version --format '{{.Client.Version}}')
[ "$(printf '%s\n4.4.0\n' "$podman_version" | sort -V | head -1)" = 4.4.0 ] || die "Podman 4.4 or later is required (found $podman_version)."
compose_version=$(docker-compose version --short 2>/dev/null | sed 's/^v//')
[ "$(printf '%s\n2.24.0\n' "$compose_version" | sort -V | head -1)" = 2.24.0 ] || die "docker-compose 2.24 or later is required (found ${compose_version:-none})."
# The API socket serves Compose and the station manager. podman-restart starts
# the containers again after a reboot. Lingering keeps them running without a login.
systemctl --user enable --now podman.socket >/dev/null 2>&1 || die "Could not start podman.socket for $(id -un) (systemd --user is required)."
systemctl --user enable podman-restart.service >/dev/null 2>&1 || true
if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
  loginctl enable-linger "$(id -un)" 2>/dev/null || sudo loginctl enable-linger "$(id -un)" \
    || info "Could not enable lingering: Comma stops when $(id -un) logs out."
fi
PODMAN_SOCKET="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"
info "Podman $podman_version (rootless, user $(id -un)), Compose $compose_version"

# ---- Files ----------------------------------------------------------------
echo
ask DIR "Install directory" "${COMMA_DIR:-$HOME/comma}"
mkdir -p "$DIR" || die "Cannot create $DIR."
DIR=$(cd "$DIR" && pwd)
[ -w "$DIR" ] || die "$DIR is not writable by $(id -un)."
cd "$DIR"

info "Downloading deployment files..."
for f in "${FILES[@]}"; do
  mkdir -p "$(dirname "$f")"
  curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 --retry-all-errors "$REPO_RAW/$f" -o "$f.tmp" || die "Download failed: $REPO_RAW/$f"
  mv "$f.tmp" "$f"
done
chmod +x builder/station.sh builder/drive/*.sh builder/station/entrypoint.sh builder/station/drive-sync.sh
mkdir -p stations
info "Downloaded deployment files to $DIR"

# ---- Configuration --------------------------------------------------------
configure=y
if [ -f .env ]; then
  echo
  confirm "An existing .env was found. Reconfigure it? (No keeps it and only updates)" n || configure=n
fi

set_env() { # set_env KEY VALUE: replace or append KEY in .env.new
  local key="$1" value="$2"
  case "$value" in *"'"* | *$'\n'*) die "$key cannot contain a single quote or a newline." ;; esac
  # Single quotes keep spaces, #, $ and backslashes literal for Compose and sh.
  [[ "$value" =~ ^[A-Za-z0-9_./:@+-]*$ ]] || value="'$value'"
  if grep -q "^${key}=" .env.new; then
    K="$key" V="$value" awk 'index($0, ENVIRON["K"] "=") == 1 {print ENVIRON["K"] "=" ENVIRON["V"]; next} {print}' .env.new > .env.tmp
    mv .env.tmp .env.new
  else
    printf '%s=%s\n' "$key" "$value" >> .env.new
  fi
}

if [ "$configure" = y ]; then
  cp .env.example .env.new

  echo
  bold "Access"
  echo "  1) Local only (http://localhost, login codes in the local Mailpit inbox)"
  echo "  2) Public domain behind your HTTPS reverse proxy"
  while :; do
    ask MODE "Choose 1 or 2" "1"
    MODE=$(printf '%s' "$MODE" | tr -d '[:space:]).' | tr '[:upper:]' '[:lower:]')
    case "$MODE" in
      1 | local | lokal) MODE=1; info "Mode: local only"; break ;;
      2 | public | publik) MODE=2; info "Mode: public domain"; break ;;
      *) echo "  Type 1 or 2." ;;
    esac
  done

  # Host ports: a running Comma keeps its ports. Otherwise, move past ports that
  # another program (or another Podman container) listens on.
  had_stack=n
  podman container exists comma-comma-1 2>/dev/null && [ -f .env ] && had_stack=y
  taken=""
  port_free() { # port_free PORT [COUNT]: true when PORT..PORT+COUNT-1 are free
    local q
    for ((q = $1; q < $1 + ${2:-1}; q++)); do
      ss -Hltn "( sport = :$q )" 2>/dev/null | grep -q . && return 1
      case " $taken " in *" $q "*) return 1 ;; esac
    done
    return 0
  }
  pick_port() { # pick_port KEY DEFAULT [COUNT]: stores a free port in KEY
    local p=$2 q
    if [ "$had_stack" = y ]; then
      p=$(sed -n "s/^$1=//p" .env | tail -1); p=${p:-$2}
    else
      until port_free "$p" "${3:-1}"; do p=$((p + ${3:-1})); done
      [ "$p" = "$2" ] || info "Port $2 is in use: $1=$p"
    fi
    for ((q = p; q < p + ${3:-1}; q++)); do taken="$taken $q"; done
    set_env "$1" "$p"
    printf -v "$1" '%s' "$p"
  }
  pick_port COMMA_HTTP_PORT 8080
  pick_port COMMA_API_PORT 8081
  pick_port COMMA_ADMIN_PORT 8082
  pick_port COMMA_MAILPIT_PORT 8025
  pick_port COMMA_SALIX_PORT 4000
  pick_port SYNCH_PORT 8090
  pick_port STATION_CODE_SERVER_PORT 8443 50  # one code-server port per station

  if [ "$MODE" = 1 ]; then
    PUBLIC_URL=http://localhost:$COMMA_HTTP_PORT API_URL=http://localhost:$COMMA_API_PORT ADMIN_URL=http://localhost:$COMMA_ADMIN_PORT
    ask_email OWNER
  else
    while :; do
      ask_required DOMAIN "Base domain (for example example.com)"
      DOMAIN=$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]' | sed -E 's#^[a-z]+://##; s#/.*$##; s#\.$##')
      [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] && break
      echo "  Enter a domain name such as example.com."
    done
    # Comma always runs on subdomains; the base domain itself is not used.
    PUBLIC_URL="https://app.$DOMAIN" API_URL="https://api.$DOMAIN" ADMIN_URL="https://admin.$DOMAIN"
    info "Web:   $PUBLIC_URL"
    info "API:   $API_URL"
    info "Admin: $ADMIN_URL"
    ask_email OWNER
  fi
  set_env COMMA_PUBLIC_URL "${PUBLIC_URL%/}"
  set_env COMMA_API_URL "${API_URL%/}"
  set_env COMMA_ADMIN_URL "${ADMIN_URL%/}"
  set_env COMMA_OWNER_EMAIL "$OWNER"
  if confirm "Allow public signup?" n; then set_env COMMA_ALLOW_SIGNUP true; else set_env COMMA_ALLOW_SIGNUP false; fi

  echo
  bold "Model provider"
  echo "  Comma needs an instance model to prepare each workspace."
  echo "  It accepts any OpenAI-compatible endpoint (OpenAI, OpenRouter, Gemini, Groq, Ollama)."
  echo "  Without an API key, the installer stores a placeholder key: workspaces start,"
  echo "  and each user signs in with a ChatGPT or Claude plan in Settings > Model & API."
  echo "  Features that call the instance model then fail until you set a real key."
  if confirm "Do you have an API key for a model provider?" y; then
    ask LLM_URL "Base URL" "https://api.openai.com/v1"
    ask LLM_PROTOCOL "Protocol" "chat_completions"
    ask_required LLM_MODEL "Model ID" "gpt-4.1"
    while :; do
      ask_secret LLM_KEY "API key"
      [ -n "$LLM_KEY" ] && break
      echo "  The API key is required. Answer No to the previous question if you have none."
    done
    ask LLM_CTX "Context tokens" "128000"
    ask LLM_MAX "Max output tokens" "8192"
    set_env COMMA_LLM_BASE_URL "$LLM_URL"
    set_env COMMA_LLM_PROTOCOL "$LLM_PROTOCOL"
    set_env COMMA_LLM_MODEL "$LLM_MODEL"
    set_env COMMA_LLM_API_KEY "$LLM_KEY"
    set_env COMMA_LLM_CONTEXT_TOKENS "$LLM_CTX"
    set_env COMMA_LLM_MAX_TOKENS "$LLM_MAX"
  else
    set_env COMMA_LLM_API_KEY placeholder
    info "Stored a placeholder key. Sign in with a ChatGPT or Claude plan after login."
  fi
  ask_secret EXA "Exa API key for web search (optional)"
  set_env COMMA_EXA_API_KEY "$EXA"

  if [ "$MODE" != 1 ]; then
    echo
    bold "Mail (login codes)"
    ask_required SMTP_HOST "SMTP host"
    ask SMTP_PORT "SMTP port" "587"
    ask_required SMTP_FROM "Sender address"
    ask SMTP_USER "SMTP username" ""
    ask_secret SMTP_PASS "SMTP password"
    if [ "$SMTP_PORT" = 465 ]; then SMTP_SSL=true SMTP_TLS=never; else SMTP_SSL=false SMTP_TLS=always; fi
    set_env COMMA_SMTP_HOST "$SMTP_HOST"
    set_env COMMA_SMTP_PORT "$SMTP_PORT"
    set_env COMMA_SMTP_FROM "$SMTP_FROM"
    set_env COMMA_SMTP_USERNAME "$SMTP_USER"
    set_env COMMA_SMTP_PASSWORD "$SMTP_PASS"
    set_env COMMA_SMTP_TLS "$SMTP_TLS"
    set_env COMMA_SMTP_SSL "$SMTP_SSL"
  fi

  echo
  bold "Drive and stations"
  echo "  Drive: each workspace gets its own Drive, stored in the local MinIO."
  if confirm "Enable Drive?" y; then
    set_env COMMA_DRIVE 1
    # Stations reach the Drive control plane through the reverse proxy in public mode.
    [ "$MODE" = 1 ] || set_env SYNCH_STATION_URL "https://sync.$DOMAIN"
  else
    set_env COMMA_DRIVE 0
  fi
  echo "  Stations: each workspace gets its own Linux container (Debian) where the agent"
  echo "  runs commands, with code-server and ~/Drive synced with the workspace Drive."
  if confirm "Create a station for every workspace automatically?" y; then
    set_env COMMA_STATIONS 1
    ask S_CPUS "  CPUs per station" "2"
    ask S_MEM "  Memory per station" "4g"
    ask S_DISK "  Disk quota per station (soft: the station stops above it)" "20G"
    set_env STATION_CPUS "$S_CPUS"; set_env STATION_MEMORY "$S_MEM"
    set_env STATION_DISK "$S_DISK"
    # Dev servers open at <port>-<station>.<domain> (wildcard DNS needed).
    [ "$MODE" = 1 ] || set_env STATION_PROXY_DOMAIN "$DOMAIN"
  else
    set_env COMMA_STATIONS 0
  fi

  echo
  bold "Image"
  ask TAG "Image tag (latest, sha-<commit>, or YYYYMMDD)" "latest"
  set_env COMMA_IMAGE_TAG "$TAG"

  [ -f .env ] && cp .env ".env.backup.$(date +%Y%m%d%H%M%S)"
  mv .env.new .env
  chmod 600 .env .env.backup.* 2>/dev/null || true
  info "Saved $DIR/.env"
fi

# Host-specific keys follow the current install, also without reconfiguring.
if [ -f .env ]; then
  cp .env .env.new
  set_env COMMA_DIR "$DIR"
  set_env PODMAN_SOCKET "$PODMAN_SOCKET"
  mv .env.new .env
  chmod 600 .env
fi

# ---- Start ----------------------------------------------------------------
if ! grep -Eq '^COMMA_LLM_API_KEY=.+' .env; then
  echo
  echo "  COMMA_LLM_API_KEY is empty, so workspaces cannot be prepared."
  echo "  Run the installer again and reconfigure, or set the key in $DIR/.env."
  confirm "Continue anyway?" n || exit 1
fi
COMPOSE="podman compose -f compose.yaml -f builder/compose.ghcr.yaml"
if ! grep -Eq '^COMMA_DRIVE=0([[:space:]]|$)' .env || ! grep -Eq '^COMMA_STATIONS=0([[:space:]]|$)' .env; then
  COMPOSE="$COMPOSE -f builder/compose.workspaces.yaml"
fi
# compose.local.yaml holds host-specific overrides and survives updates.
if [ -f compose.local.yaml ]; then
  COMPOSE="$COMPOSE -f compose.local.yaml"
  info "Using compose.local.yaml"
fi
export PODMAN_COMPOSE_WARNING_LOGS=false
echo
bold "Pulling images"
$COMPOSE pull
bold "Starting Comma"
# synch-cp, synch-dp and the controller share the comma container's network, so
# Podman cannot replace comma while they exist. They keep no state in the container.
for c in comma-synch-cp-1 comma-synch-dp-1 comma-controller-1; do
  podman rm -f "$c" >/dev/null 2>&1 || true
done
if [ "$configure" = y ]; then
  # A changed .env must regenerate /config/config.json, so rerun configure.
  $COMPOSE up -d --remove-orphans --force-recreate configure comma
fi
$COMPOSE up -d --remove-orphans
if [ "$configure" != y ] && podman inspect comma-controller-1 >/dev/null 2>&1; then
  # Reload updated bind-mounted controller scripts after an in-place update.
  $COMPOSE restart controller >/dev/null 2>&1 || true
fi

# ---- Strict cleanup: keep only running containers and the images they use ----
prune_old() {
  # Finished one-shot jobs (configure, bucket setup) and any other stopped Comma container.
  podman ps -aq --filter label=com.docker.compose.project=comma --filter status=exited --filter status=created \
    | xargs -r podman rm -f >/dev/null
  podman ps -aq --filter label=comma.station=1 --filter status=exited --filter status=created \
    | xargs -r podman rm -f >/dev/null
  used=$(podman ps --no-trunc --format '{{.ImageID}}')
  repos=$( { $COMPOSE config --images 2>/dev/null; echo localhost/comma-station; echo ghcr.io/afk-surf/synchronicity/tools; echo docker.io/library/debian; } \
    | sed -E 's/\x1b\[[0-9;]*m//g; s/@.*//; s/:[^:/]+$//; /^[^/]+$/s|^|docker.io/library/|; /^[^./]+\//s|^|docker.io/|' | sort -u)
  podman images --no-trunc --format '{{.ID}} {{.Repository}}' | while read -r id repo; do
    case "$repo" in
      '<none>') ;;  # dangling layers of an older pull
      *) printf '%s\n' "$repos" | grep -Fxq "$repo" || continue ;;
    esac
    printf '%s\n' "$used" | grep -q "${id#sha256:}" && continue
    podman rmi -f "$id" >/dev/null 2>&1 || true
  done
}
prune_old
info "Removed stopped Comma containers and unused images"

# ---- Checks ---------------------------------------------------------------
wait_healthy() {
  local i
  for i in $(seq 1 60); do
    [ "$(podman inspect -f '{{.State.Health.Status}}' comma-comma-1 2>/dev/null)" = healthy ] && return 0
    sleep 5
  done
  return 1
}

echo
bold "Checking the server"
if ! wait_healthy; then
  echo "  The comma service is not healthy after 5 minutes."
  echo "  Read the logs: cd $DIR && $COMPOSE logs --tail 100 comma"
else
  info "Server is healthy"
  # The agent calls model providers, so the server needs internet access.
  if podman exec comma-comma-1 curl -s -o /dev/null -m 8 https://api.openai.com; then
    info "Internet access and DNS work"
  else
    echo "  The server cannot reach https://api.openai.com. Check the network and DNS of this host."
  fi
fi

# shellcheck disable=SC1091
set -a; . ./.env; set +a
echo
bold "Comma is starting. The first start can take a few minutes."
info "Web:    $COMMA_PUBLIC_URL"
info "Admin:  $COMMA_ADMIN_URL"
info "API:    $COMMA_API_URL"
case "$COMMA_PUBLIC_URL" in
  http://localhost*) info "Inbox:  http://localhost:${COMMA_MAILPIT_PORT:-8025} (login codes)" ;;
  *)
    info "Point your HTTPS reverse proxy at this host:"
    info "  ${COMMA_PUBLIC_URL#https://} -> 127.0.0.1:${COMMA_HTTP_PORT:-8080}"
    info "  ${COMMA_API_URL#https://} -> 127.0.0.1:${COMMA_API_PORT:-8081}"
    info "  ${COMMA_ADMIN_URL#https://} -> 127.0.0.1:${COMMA_ADMIN_PORT:-8082}"
    [ -n "${SYNCH_STATION_URL:-}" ] && info "  ${SYNCH_STATION_URL#https://} -> 127.0.0.1:${SYNCH_PORT:-8090} (Drive for stations)"
    ;;
esac
echo
info "Status:  cd $DIR && $COMPOSE ps"
info "Logs:    cd $DIR && $COMPOSE logs -f comma"
info "Stations: $DIR/builder/station.sh list (code-server passwords: ~/.config/code-server/config.yaml in each station)"
info "Back up the config, postgres, objects, clickhouse, and redis volumes together."
info "Never run 'podman compose down -v': it deletes the instance."
