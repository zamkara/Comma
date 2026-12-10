#!/bin/sh
# One-shot, idempotent Drive bootstrap against the local control plane:
# admin session, org "comma", network "default" with hosting and browse on,
# the data plane and its token, the publishing node, and the member key Comma
# uses. State goes to /state (shared with the other Drive services).
set -eu
cp=http://127.0.0.1:8090
st=/state
until [ -s /etc/synch-controlplane/session.secret ]; do sleep 2; done
CP_SESSION_SECRET=$(cat /etc/synch-controlplane/session.secret); export CP_SESSION_SECRET
cp_run() { sh /opt/synch-controlplane/entrypoint.sh run "$@"; }
until curl -fsS "$cp/healthz" >/dev/null 2>&1; do sleep 2; done

link=$(cp_run seed-admin admin@comma.local 2>&1 | grep -o 'http://[^ ]*redeem?token=[A-Za-z0-9_-]*')
curl -fsS -c /tmp/cj -o /dev/null "$link"
csrf=$(curl -fsS -b /tmp/cj "$cp/api/me" | sed -E 's/.*"csrf":"([^"]+)".*/\1/')
api() { curl -sS -b /tmp/cj -H "x-csrf: $csrf" -H 'content-type: application/json' "$@"; }

api -X POST -d '{"slug":"comma","name":"Comma"}' "$cp/api/orgs" >/dev/null
api -X POST -d '{"name":"default"}' "$cp/api/orgs/comma/networks" >/dev/null
api -X PUT -d '{"enabled":true}' "$cp/api/orgs/comma/networks/default/cloud-hosting/enabled" >/dev/null
api -X PUT -d '{"enabled":true}' "$cp/api/orgs/comma/networks/default/browse/enabled" >/dev/null

if [ ! -s "$st/dp.token" ]; then
  cp_run dataplane register comma-dp >/dev/null 2>&1 || true
  cp_run dataplane-key mint dp --dp comma-dp 2>/dev/null | grep -o 'synchdp_[A-Za-z0-9_-]*' | tail -1 > "$st/dp.token.tmp"
  [ -s "$st/dp.token.tmp" ] && mv "$st/dp.token.tmp" "$st/dp.token"
fi
cp_run dataplane assign comma default comma-dp >/dev/null 2>&1 || true

# The node writes its key on first start; register it once.
until [ -s "$st/node.nk" ]; do sleep 2; done
if [ ! -f "$st/node.registered" ]; then
  api -d "{\"label\":\"comma-node\",\"nk\":\"$(cat "$st/node.nk")\",\"addr\":\"127.0.0.1:7470\"}" \
    "$cp/api/orgs/comma/networks/default/devices" | grep -q '"ok":true' && touch "$st/node.registered"
fi

if [ ! -s "$st/member.key" ]; then
  api -X POST -d '{"name":"comma-drive","role":"member"}' "$cp/api/orgs/comma/api-keys" \
    | sed -nE 's/.*"token":"([^"]+)".*/\1/p' > "$st/member.key.tmp"
  [ -s "$st/member.key.tmp" ] && mv "$st/member.key.tmp" "$st/member.key"
fi
chmod 600 "$st"/*.key "$st"/*.token 2>/dev/null || true
[ -s "$st/member.key" ] && [ -s "$st/dp.token" ] && [ -f "$st/node.registered" ] || { echo "Drive setup incomplete" >&2; exit 1; }
echo "Drive setup complete"
