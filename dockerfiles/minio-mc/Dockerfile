# =============================================================================
# MinIO client (mc), built from the upstream source release.
#
# WHY THIS EXISTS
# ---------------
# Same reason as dockerfiles/minio: quay.io/minio/mc is no longer publicly
# pullable. The chart's bucket, user and policy Jobs run `/usr/bin/mc` under
# /bin/sh, so the DHI busybox base from this repo's mirror supplies the shell.
#
# Bump: change MC_TAG and MC_COMMIT together, and mirror the tag in
# helm/common-services/values.yaml (minio.mcImage.tag).
#
# BUILD  docker build -t <registry>/minio-mc:<MC_TAG> dockerfiles/minio-mc
# Consumed by helm/common-services (minio.mcImage). Workflow: build-minio-image.yml.
# =============================================================================
ARG BUILDER=golang:1.24-alpine
ARG BASE=ghcr.io/blue-dots-economy/dhi/busybox:1.38-alpine

FROM ${BUILDER} AS build
ARG MC_TAG=RELEASE.2025-08-13T08-35-41Z
ARG MC_COMMIT=7394ce0dd2a80935aded936b09fa12cbb3cb8096
RUN apk add --no-cache git ca-certificates
RUN git clone --depth 1 --branch "${MC_TAG}" https://github.com/minio/mc /src
WORKDIR /src
# A moved or re-pushed tag must fail the build, not ship different code.
RUN test "$(git rev-parse HEAD)" = "${MC_COMMIT}"
RUN CGO_ENABLED=0 go build -tags kqueue -trimpath -ldflags "$(go run buildscripts/gen-ldflags.go)" -o /out/mc

FROM ${BASE}
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /out/mc /usr/bin/mc
USER 1000:1000
HEALTHCHECK NONE
ENTRYPOINT ["/usr/bin/mc"]
