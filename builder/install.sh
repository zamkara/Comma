#!/usr/bin/env bash
# Comma self-host installer for the zamkara/Comma GHCR images.
#
#   curl -fsSL https://raw.githubusercontent.com/zamkara/Comma/main/builder/install.sh | bash
#
# Run it again to update: it keeps the existing .env unless you choose to
# reconfigure, then pulls the images and restarts the stack.
set -euo pipefail

REPO_RAW="${COMMA_REPO_RAW:-https://raw.githubusercontent.com/zamkara/Comma/main}"
FILES=(
  compose.yaml
  builder/compose.ghcr.yaml
  selfhost/configure.py
  selfhost/entrypoint.sh
  .env.example
)

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }

# Prompts read from the terminal, so the script also works with `curl | bash`.
exec 3</dev/tty 2>/dev/null || die "No terminal available. Download the script and run it with bash."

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
info "Architecture: $ARCH (Docker pulls the matching image automatically)"

SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO="sudo"

if ! command -v docker >/dev/null 2>&1; then
  echo
  if confirm "Docker is not installed. Install it with the official script (get.docker.com)?" y; then
    curl -fsSL https://get.docker.com | $SUDO sh
  else
    die "Install Docker 23 or later, then run this script again."
  fi
fi

DOCKER="docker"
if ! docker info >/dev/null 2>&1; then
  if [ -n "$SUDO" ] && $SUDO docker info >/dev/null 2>&1; then
    DOCKER="$SUDO docker"
  else
    die "Cannot reach the Docker daemon. Start Docker, then run this script again."
  fi
fi

docker_major=$($DOCKER version --format '{{.Server.Version}}' | cut -d. -f1)
[ "$docker_major" -ge 23 ] 2>/dev/null || die "Docker 23 or later is required for zstd image layers (found $($DOCKER version --format '{{.Server.Version}}'))."

compose_version=$($DOCKER compose version --short 2>/dev/null | sed 's/^v//') \
  || die "Docker Compose v2 is missing. Install the docker-compose-plugin package."
if [ "$(printf '%s\n2.24.0\n' "$compose_version" | sort -V | head -1)" != 2.24.0 ]; then
  die "Docker Compose 2.24 or later is required (found $compose_version)."
fi
info "Docker $($DOCKER version --format '{{.Server.Version}}'), Compose $compose_version"

# ---- Files ----------------------------------------------------------------
echo
ask DIR "Install directory" "${COMMA_DIR:-/opt/comma}"
if [ ! -d "$DIR" ]; then
  mkdir -p "$DIR" 2>/dev/null || { $SUDO mkdir -p "$DIR" && $SUDO chown "$(id -u):$(id -g)" "$DIR"; }
fi
[ -w "$DIR" ] || die "$DIR is not writable by $(id -un)."
cd "$DIR"

info "Downloading deployment files..."
for f in "${FILES[@]}"; do
  mkdir -p "$(dirname "$f")"
  curl -fsSL --connect-timeout 10 --max-time 60 --retry 3 --retry-all-errors "$REPO_RAW/$f" -o "$f.tmp" || die "Download failed: $REPO_RAW/$f"
  mv "$f.tmp" "$f"
done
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

  if [ "$MODE" = 1 ]; then
    PUBLIC_URL=http://localhost:8080 API_URL=http://localhost:8081 ADMIN_URL=http://localhost:8082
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
  bold "Image"
  ask TAG "Image tag (latest, sha-<commit>, or YYYYMMDD)" "latest"
  set_env COMMA_IMAGE_TAG "$TAG"

  [ -f .env ] && cp .env ".env.backup.$(date +%Y%m%d%H%M%S)"
  mv .env.new .env
  chmod 600 .env .env.backup.* 2>/dev/null || true
  info "Saved $DIR/.env"
fi

# ---- Start ----------------------------------------------------------------
if ! grep -Eq '^COMMA_LLM_API_KEY=.+' .env; then
  echo
  echo "  COMMA_LLM_API_KEY is empty, so workspaces cannot be prepared."
  echo "  Run the installer again and reconfigure, or set the key in $DIR/.env."
  confirm "Continue anyway?" n || exit 1
fi
COMPOSE="$DOCKER compose -f compose.yaml -f builder/compose.ghcr.yaml"
# compose.local.yaml holds host-specific overrides (for example DNS) and survives updates.
if [ -f compose.local.yaml ]; then
  COMPOSE="$COMPOSE -f compose.local.yaml"
  info "Using compose.local.yaml"
fi
echo
bold "Pulling images"
$COMPOSE pull
bold "Starting Comma"
if [ "$configure" = y ]; then
  # A changed .env must regenerate /config/config.json, so rerun configure.
  $COMPOSE up -d --remove-orphans --force-recreate configure comma
fi
$COMPOSE up -d --remove-orphans

# ---- Checks ---------------------------------------------------------------
wait_healthy() {
  local i
  for i in $(seq 1 60); do
    [ "$($DOCKER inspect -f '{{.State.Health.Status}}' "$($COMPOSE ps -q comma)" 2>/dev/null)" = healthy ] && return 0
    sleep 5
  done
  return 1
}
in_comma() { $COMPOSE exec -T comma "$@"; }

echo
bold "Checking the server"
if ! wait_healthy; then
  echo "  The comma service is not healthy after 5 minutes."
  echo "  Read the logs: cd $DIR && $COMPOSE logs --tail 100 comma"
else
  info "Server is healthy"
  # The agent calls model providers, so the server needs DNS and internet access.
  dns_ok=n net_ok=n
  in_comma curl -s -o /dev/null -m 8 https://api.openai.com && dns_ok=y
  in_comma curl -s -o /dev/null -m 8 https://1.1.1.1 && net_ok=y
  if [ "$dns_ok" = y ]; then
    info "Internet access and DNS work"
  elif [ "$net_ok" = y ]; then
    echo "  Containers reach the internet, but DNS does not resolve."
    if [ -f compose.local.yaml ]; then
      echo "  Add 'dns: [1.1.1.1, 9.9.9.9]' to the comma and migrate services in"
      echo "  $DIR/compose.local.yaml, then run this installer again."
    elif confirm "Write compose.local.yaml with public DNS servers (1.1.1.1, 9.9.9.9)?" y; then
      cat > compose.local.yaml <<'YAML'
# Host-specific overrides. The installer keeps this file and includes it.
# The container engine's DNS cannot reach an upstream resolver on this host.
services:
  comma:
    dns: [1.1.1.1, 9.9.9.9]
  migrate:
    dns: [1.1.1.1, 9.9.9.9]
YAML
      COMPOSE="$COMPOSE -f compose.local.yaml"
      $COMPOSE up -d comma
      wait_healthy || true
      if in_comma curl -s -o /dev/null -m 8 https://api.openai.com; then
        info "DNS works now"
      else
        echo "  DNS still fails. Check the DNS settings of your container engine."
      fi
    fi
  else
    echo "  Containers cannot reach the internet. A host firewall probably drops"
    echo "  forwarded traffic. With UFW, add these lines after '# End required lines'"
    echo "  in /etc/ufw/before.rules, then run 'sudo ufw reload':"
    echo "    -A ufw-before-forward -i <bridge>+ -j ACCEPT"
    echo "    -A ufw-before-forward -o <bridge>+ -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    echo "  Use your engine's bridge prefix: docker uses 'br-' and 'docker0', Kiri uses 'kiri'."
    echo "  Then run this installer again."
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
  http://localhost*) info "Inbox:  http://localhost:8025 (login codes)" ;;
  *)
    info "Point your HTTPS reverse proxy at this host:"
    info "  ${COMMA_PUBLIC_URL#https://} -> 127.0.0.1:8080"
    info "  ${COMMA_API_URL#https://} -> 127.0.0.1:8081"
    info "  ${COMMA_ADMIN_URL#https://} -> 127.0.0.1:8082"
    ;;
esac
echo
info "Status:  cd $DIR && $COMPOSE ps"
info "Logs:    cd $DIR && $COMPOSE logs -f comma"
info "Back up the config, postgres, objects, clickhouse, and redis volumes together."
info "Never run 'docker compose down -v': it deletes the instance."
