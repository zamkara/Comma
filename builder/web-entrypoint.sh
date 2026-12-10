#!/busybox/sh
# Copies the pristine bundles to /srv and writes the API origin into them.
# Runs on every start, so a changed COMMA_API_URL takes effect on restart.
set -eu
export PATH=/busybox:$PATH
api="${COMMA_API_URL:-http://localhost:8081}"
api="${api%/}"
rm -rf /srv/web /srv/admin
cp -R /opt/comma-web/web /opt/comma-web/admin /srv/
cp /opt/comma-web/source.tar.gz /opt/comma-web/LICENSE /srv/
escaped=$(printf '%s' "$api" | sed 's/[&|\\]/\\&/g')
grep -rlF "$API_URL_TOKEN" /srv/web /srv/admin | while read -r f; do
  sed -i "s|$API_URL_TOKEN|$escaped|g" "$f"
done
exec /usr/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
