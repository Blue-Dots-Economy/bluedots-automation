# =============================================================================
# MinIO server, built from the upstream source release.
#
# WHY THIS EXISTS
# ---------------
# quay.io/minio/minio is no longer publicly pullable and the community edition
# is source-only, so the chart's image comes from our own GHCR instead. This
# builds the pinned release tag with upstream's own build flags (static, CGO
# off) onto the DHI busybox base from this repo's mirror: the chart's startup
# command needs /bin/sh and /usr/bin/docker-entrypoint.sh.
#
# Bump: change MINIO_TAG and MINIO_COMMIT together, and mirror the tag in
# helm/common-services/values.yaml (minio.image.tag).
#
# BUILD  docker build -t <registry>/minio:<MINIO_TAG> dockerfiles/minio
# Consumed by helm/common-services (minio.image). Workflow: build-minio-image.yml.
# =============================================================================
ARG BUILDER=golang:1.24-alpine
ARG BASE=ghcr.io/blue-dots-economy/dhi/busybox:1.38-alpine

FROM ${BUILDER} AS build
ARG MINIO_TAG=RELEASE.2025-10-15T17-29-55Z
ARG MINIO_COMMIT=9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a
RUN apk add --no-cache git ca-certificates
RUN git clone --depth 1 --branch "${MINIO_TAG}" https://github.com/minio/minio /src
WORKDIR /src
# A moved or re-pushed tag must fail the build, not ship different code.
RUN test "$(git rev-parse HEAD)" = "${MINIO_COMMIT}"
RUN CGO_ENABLED=0 go build -tags kqueue -trimpath -ldflags "$(go run buildscripts/gen-ldflags.go)" -o /out/minio

FROM ${BASE}
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /out/minio /usr/bin/minio
COPY --from=build /src/dockerscripts/docker-entrypoint.sh /usr/bin/docker-entrypoint.sh
# The base runs as a non-root user and has no "root" passwd entry, so use the numeric id.
USER 0
RUN mkdir -p /data && chown 1000:1000 /data
VOLUME ["/data"]
USER 1000:1000
HEALTHCHECK NONE
ENTRYPOINT ["/usr/bin/docker-entrypoint.sh"]
CMD ["minio"]
