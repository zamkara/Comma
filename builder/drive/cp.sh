#!/bin/sh
# Synchronicity control plane for Comma Drive. Creates the zone key and session
# secret on first start, then serves. The zone is private (sync.test) and is
# trusted through anchor.key, so no public DNS is needed.
set -eu
etc=/etc/synch-controlplane
cp_run() { sh /opt/synch-controlplane/entrypoint.sh run "$@"; }
if [ ! -f "$etc/csk.key" ]; then
  out=$(cp_run keygen "$CP_BASE_DOMAIN" "$etc/csk.key")
  printf '%s\n' "$out" | grep ' IN DNSKEY ' > "$etc/anchor.key"
fi
[ -f "$etc/session.secret" ] || head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$etc/session.secret"
CP_SESSION_SECRET=$(cat "$etc/session.secret")
export CP_SESSION_SECRET
exec sh /opt/synch-controlplane/entrypoint.sh run serve
