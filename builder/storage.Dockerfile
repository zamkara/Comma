# MinIO and mc binaries from the upstream build stages, on distroless.
# :debug adds busybox so compose can keep its `sh -c` wrappers and use
# `wget` for the MinIO healthcheck (the image has no curl).
FROM gcr.io/distroless/static-debian12:debug AS base
ENV PATH=/usr/bin:/busybox

FROM base AS minio
COPY --from=upstream-minio /out/minio /usr/bin/minio
COPY --from=upstream-minio /src/LICENSE /licenses/LICENSE
SHELL ["/busybox/sh", "-c"]
RUN mkdir -p /bin && ln -sf /busybox/sh /bin/sh
ENTRYPOINT ["minio"]
CMD ["server", "/data"]

FROM base AS mc
COPY --from=upstream-mc /out/mc /usr/bin/mc
COPY --from=upstream-mc /src/LICENSE /src/CREDITS /licenses/
SHELL ["/busybox/sh", "-c"]
RUN mkdir -p /bin && ln -sf /busybox/sh /bin/sh
ENTRYPOINT ["mc"]
