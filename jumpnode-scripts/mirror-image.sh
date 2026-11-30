#!/usr/bin/env bash
set -euo pipefail

# mirror-image.sh — pull image(s) from GHCR and push them into TCL's Harbor
# registry for ALIMCO. The cluster's kubelet has zero internet egress, so
# every image it pulls has to already exist in Harbor first.
#
# Lives on the jump node at ~/mirror-image.sh (clouduser@100.108.90.99),
# flat in the home dir alongside mirror-signals-79c70c9.sh, check-egress-again.sh
# etc. — that's the existing convention there, no ~/bin/. This is the local
# mirror copy — the jump node has no git access to this repo, so this file is
# the durable record; re-scp after any edit.
#
# Usage:
#   ./mirror-image.sh <image>[:<tag>] [<image>[:<tag>] ...]
#   ./mirror-image.sh -f <file-with-one-image-per-line> [<image>[:<tag>] ...]
# <image> is either <repo>/<service> (signals-dpg/api) or a bare single-segment
# GHCR image (keycloak-server, notification-service) — both publish straight
# under ghcr.io/blue-dots-economy/. A -f file may mix blank lines and #-comments;
# both sources (file + positional args) combine into one run.
#
# Example:
#   ./mirror-image.sh signals-dpg/api:sha-32d870a keycloak-server:202610-s1-rc1
#   ./mirror-image.sh -f images.txt
#
# One-time prerequisite on this jump node (already done):
#   docker login ghcr.io                                                      # pull side
#   docker login vcr-blralimcr01-37825-blrcat1sp1.cloudservices.tatacommunications.com  # push side, robot$alimco

GHCR_SOURCE="${GHCR_SOURCE:-ghcr.io/blue-dots-economy}"
HARBOR_DEST="${HARBOR_DEST:-vcr-blralimcr01-37825-blrcat1sp1.cloudservices.tatacommunications.com/blralimcr01/blue-dots-economy}"

images=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--file)
      file="$2"
      shift 2
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        images+=("$line")
      done < "$file"
      ;;
    *)
      images+=("$1")
      shift
      ;;
  esac
done

if [[ ${#images[@]} -eq 0 ]]; then
  echo "Usage: $0 <image>[:<tag>] [<image>[:<tag>] ...]" >&2
  echo "       $0 -f <file-with-one-image-per-line> [<image>[:<tag>] ...]" >&2
  echo "Example: $0 signals-dpg/api:sha-32d870a keycloak-server:202610-s1-rc1" >&2
  exit 1
fi

for image in "${images[@]}"; do
  if [[ ! "$image" =~ ^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)?:[a-zA-Z0-9_.-]+$ ]]; then
    echo "Skipping '$image' — expected <repo>/<service>:<tag> or <service>:<tag>, e.g. signals-dpg/api:sha-abc1234 or keycloak-server:sha-abc1234" >&2
    continue
  fi

  src="${GHCR_SOURCE}/${image}"
  dest="${HARBOR_DEST}/${image}"

  echo "=== ${image} ==="
  echo "pull  ${src}"
  docker pull "${src}"

  echo "tag   -> ${dest}"
  docker tag "${src}" "${dest}"

  echo "push  ${dest}"
  docker push "${dest}"

  echo "cleanup local copies (jump node has limited disk)"
  docker rmi "${src}" "${dest}" >/dev/null

  echo "done: ${image}"
  echo
done
