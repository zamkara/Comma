# One isolated Comma station per user. Build with a distro base, for example:
#   docker build --build-arg BASE=ubuntu:24.04 -t comma-station:ubuntu builder/station
ARG BASE=debian:12
FROM ${BASE}
RUN set -eu; \
    if command -v apt-get >/dev/null; then \
      apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl git tar gzip procps sudo openssh-client less nano && rm -rf /var/lib/apt/lists/*; \
    elif command -v dnf >/dev/null; then \
      dnf install -y ca-certificates curl git tar gzip procps-ng sudo openssh-clients less nano && dnf clean all; \
    elif command -v apk >/dev/null; then \
      apk add --no-cache ca-certificates curl git tar gzip procps sudo openssh-client less nano bash libstdc++ gcompat; \
    elif command -v pacman >/dev/null; then \
      pacman -Syu --noconfirm ca-certificates curl git tar gzip procps-ng sudo openssh less nano && pacman -Scc --noconfirm; \
    else echo "Unsupported base image" >&2; exit 1; fi; \
    if id -u 1000 >/dev/null 2>&1; then userdel -r "$(id -un 1000)" 2>/dev/null || deluser --remove-home "$(id -un 1000)"; fi; \
    if command -v useradd >/dev/null; then useradd -m -u 1000 -s /bin/sh station; else adduser -D -u 1000 station; fi; \
    echo 'station ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/station; chmod 440 /etc/sudoers.d/station
# Optional code-server (browser editor). Coding agents are left out:
# Comma brings its own, and users can install more themselves.
ARG WITH_CODE_SERVER=0
RUN if [ "$WITH_CODE_SERVER" = 1 ]; then \
      curl -fsSL https://code-server.dev/install.sh | sh -s -- --method standalone --prefix /usr/local; \
    fi
COPY entrypoint.sh /usr/local/bin/station-entrypoint
USER station
WORKDIR /home/station
ENTRYPOINT ["/bin/sh", "/usr/local/bin/station-entrypoint"]
