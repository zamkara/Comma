# Web + Admin static files served by Caddy on distroless.
# The :debug-nonroot variant adds busybox (~1 MB) for web-entrypoint.sh,
# which writes the runtime API origin into the bundles.
FROM docker.io/library/caddy:2.10-alpine AS caddy

FROM gcr.io/distroless/static-debian12:debug-nonroot
ARG API_URL_TOKEN
ENV API_URL_TOKEN=${API_URL_TOKEN} \
    XDG_CONFIG_HOME=/tmp/caddy/config \
    XDG_DATA_HOME=/tmp/caddy/data
COPY --from=caddy /usr/bin/caddy /usr/bin/caddy
COPY --from=repo selfhost/Caddyfile /etc/caddy/Caddyfile
COPY --from=upstream-web /src/clients/apps/web/dist /opt/comma-web/web
COPY --from=upstream-web /src/clients/apps/admin/dist /opt/comma-web/admin
COPY --from=upstream-web /source.tar.gz /opt/comma-web/source.tar.gz
COPY --from=repo LICENSE /opt/comma-web/LICENSE
COPY --chown=nonroot:nonroot --chmod=0755 web-entrypoint.sh /usr/local/bin/web-entrypoint.sh
# Writable copy of the bundles, filled at each start.
COPY --from=caddy --chown=nonroot:nonroot /srv /srv
EXPOSE 8080 8081 8082
ENTRYPOINT ["/busybox/sh", "/usr/local/bin/web-entrypoint.sh"]
