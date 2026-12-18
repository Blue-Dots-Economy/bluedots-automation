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
#   ./mirror-image.sh [--source <registry>] [--dest <registry>] <image>:<tag> [...]
#   ./mirror-image.sh [--source <registry>] [--dest <registry>] -f <list-file> [<image>:<tag> ...]
# <image> is <repo>/<service> (signals-dpg/api) or a bare <service> (keycloak-server).
# It is pulled from <source>/<image> and pushed to <dest>/<image>.
# --source  default ghcr.io/blue-dots-economy (env GHCR_SOURCE also works)
# --dest    default the ALIMCO prod Harbor project (env HARBOR_DEST also works)
# A -f file has one entry per line: "<image>:<tag> [<full-source-reference>]". The optional second
# column pulls that image from the given reference instead of <source>/<image>. Blank lines and
# #-comments are ignored; file entries and positional args combine into one run.
#
# Example:
#   ./mirror-image.sh --dest <harbor-host>/<project>/blue-dots-economy -f mirror-list.blue-dots-economy.txt
#   ./mirror-image.sh --source docker.io --dest <harbor-host>/<project> -f mirror-list.thirdparty.txt
#
# One-time prerequisite on this jump node:
#   docker login ghcr.io                          # pull side, only for private images
#   docker login <harbor-host>                    # push side, Harbor user

GHCR_SOURCE="${GHCR_SOURCE:-ghcr.io/blue-dots-economy}"
HARBOR_DEST="${HARBOR_DEST:-vcr-blralimcr01-37825-blrcat1sp1.cloudservices.tatacommunications.com/blralimcr01/blue-dots-economy}"

entries=()
add_file() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
    entries+=("$line")
  done < "$1"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source) GHCR_SOURCE="$2"; shift 2 ;;
    --dest)   HARBOR_DEST="$2"; shift 2 ;;
    -f|--file) add_file "$2"; shift 2 ;;
    *) entries+=("$1"); shift ;;
  esac
done

if [[ ${#entries[@]} -eq 0 ]]; then
  echo "Usage: $0 [--source <registry>] [--dest <registry>] <image>:<tag> [...]" >&2
  echo "       $0 [--source <registry>] [--dest <registry>] -f <list-file> [<image>:<tag> ...]" >&2
  echo "Example: $0 --dest <harbor-host>/<project>/blue-dots-economy signals-dpg/api:sha-32d870a" >&2
  exit 1
fi

for entry in "${entries[@]}"; do
  read -r image source_ref extra <<< "$entry"
  if [[ ! "$image" =~ ^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)?:[a-zA-Z0-9_.-]+$ || -n "${extra:-}" ]]; then
    echo "Skipping '$entry' — expected <repo>/<service>:<tag> or <service>:<tag>, optionally followed by a full source reference" >&2
    continue
  fi

  src="${source_ref:-${GHCR_SOURCE}/${image}}"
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
