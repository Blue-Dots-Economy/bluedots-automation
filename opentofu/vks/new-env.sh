#!/usr/bin/env bash
# Creates (or switches to) an environment directory under opentofu/vks/, and
# marks it ACTIVE for install.sh/generate-passwords.sh — no manual `cd`,
# `cp -R template ...`, or directory-name wiring needed. "Active" is recorded
# in .active-env (gitignored, local to this checkout), which install.sh and
# generate-passwords.sh read on every run regardless of the caller's pwd.
#
# Usage:
#   ./new-env.sh [name]          # default: dev-cluster
#
# First time for <name>: copies template/ -> <name>/, stripping ".example"
# from every *.example.yaml (template/ keeps the committed example names; the
# working copy gets the real names generate-passwords.sh/install.sh read).
# <name> already exists: left completely untouched — this only switches which
# environment is active, so re-running never clobbers a filled-in one.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME="${1:-dev-cluster}"

# opentofu/vks/*-cluster is the .gitignore rule that keeps a filled-in
# environment (real secrets, real domains) out of git. A name that doesn't
# match it would be silently trackable — fail loudly instead of guessing.
case "$NAME" in
    *-cluster) ;;
    *)
        echo "ERROR: name must end in -cluster (e.g. ${NAME}-cluster)." >&2
        echo "       opentofu/vks/*-cluster is the .gitignore rule that keeps a filled-in" >&2
        echo "       environment's real secrets/domains out of git." >&2
        exit 1
        ;;
esac

DEST="$SCRIPT_DIR/$NAME"

if [[ -d "$DEST" ]]; then
    echo "$DEST already exists — leaving it as-is, just switching to it."
else
    cp -R "$SCRIPT_DIR/template" "$DEST"
    for f in "$DEST"/*.example.yaml; do
        [[ -e "$f" ]] || continue
        mv "$f" "${f%.example.yaml}.yaml"
    done
    echo "Created $DEST from template/ (real filenames, no .example)."
fi

echo "$NAME" > "$SCRIPT_DIR/.active-env"
echo "Active environment: $NAME ($SCRIPT_DIR/.active-env)"
echo
echo "Next (run from opentofu/vks/ — no need to cd into $NAME/):"
echo "  vim $NAME/env.sh                         # IMAGE_REGISTRY, registry host, Harbor user"
echo "  vim $NAME/global-images.yaml             # update tags mirrored in Step 2"
echo "  bash install.sh generate_passwords       # fills global-secrets.yaml"
echo "  vim $NAME/secrets.yaml                   # hand-entered SMTP/MSG91/... (optional for now)"
echo "  vim $NAME/global-cloud-values.yaml       # host/bucket/endpoint values TCL/ALIMCO hands you"
