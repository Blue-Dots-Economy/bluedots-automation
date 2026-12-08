#!/usr/bin/env bash
#
# Resolve the exchange's keyId from the registry, after seeding, and write it
# into the generated secrets file. Ported from OpenAgriNet infra-automation.
#
# One exchange, one keypair, one osid. The loop below still reads whatever the
# seed Job reported, so the role in exchange-registry-seed.adapters[] must be
# `exchange`: that is what names the secret (exchange-adapter-keys) and the
# Deployment restarted (exchange-adapter).
#
# WHY THIS IS A SEPARATE PHASE. keyId is the osid the registry assigns when an
# adapter's public key is written. It does not exist until registry-seed has
# run, so it cannot be generated with the keypair -- manage-secrets.py emits a
# PENDING sentinel for it, deliberately, rather than inventing a value that
# would not match what the registry holds.
#
# So the bring-up is:
#
#   1. deploy the exchange release  registry and the seed Job
#   2. THIS                         read the osid back, write it into
#                                   opentofu/aws/<env>/openbao-secrets.yaml,
#                                   push to OpenBao, restart the adapter
#   3. adapters come up           with a keyId the registry will recognise
#
# Safe to re-run. It reads what the registry currently holds rather than
# remembering, so running it twice produces the same answer.
#
#   ./scripts/openbao/resolve-key-ids.sh -e dev
#   ./scripts/openbao/resolve-key-ids.sh -e dev --dry-run
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

ENVIRONMENT=""
SEED_NS="exchange"
ADAPTER_NS="exchange"
TIMEOUT=600
DRY_RUN=false
PUSH=true
RESTART=true

die()  { printf 'ERROR: %s\n' "$1" >&2; exit 1; }
info() { printf -- '-> %s\n' "$1"; }
ok()   { printf 'OK  %s\n' "$1"; }

usage() {
  cat <<'EOF'
Resolve adapter keyIds after seeding, and put them where the adapters read them.

  -e, --environment   Environment (required) -- picks opentofu/aws/<env>/openbao-secrets.yaml
  -n, --namespace     Namespace registry-seed ran in     (default: exchange)
  -a, --adapter-ns    Namespace the adapter runs in      (default: exchange)
  -t, --timeout       Seconds to wait for the seed Job   (default: 600)
      --no-push       Update the local file only; do not touch OpenBao
      --no-restart    Do not restart the adapters afterwards
  -d, --dry-run       Show what would change; write nothing
  -h, --help          This
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--environment) ENVIRONMENT="${2:-}"; shift 2 ;;
    -n|--namespace)   SEED_NS="${2:-}";     shift 2 ;;
    -a|--adapter-ns)  ADAPTER_NS="${2:-}";  shift 2 ;;
    -t|--timeout)     TIMEOUT="${2:-}";     shift 2 ;;
    --no-push)        PUSH=false;    shift ;;
    --no-restart)     RESTART=false; shift ;;
    -d|--dry-run)     DRY_RUN=true;  shift ;;
    -h|--help)        usage; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

[[ -n "$ENVIRONMENT" ]] || { usage; die "-e/--environment is required"; }
SECRETS_FILE="$REPO_DIR/opentofu/aws/${ENVIRONMENT}/openbao-secrets.yaml"
[[ -f "$SECRETS_FILE" ]] || die "no $SECRETS_FILE -- generate it first:
  ./scripts/openbao/manage-secrets.py generate --env $ENVIRONMENT --subscriber-id <exchange id>"

# Checked up front rather than at the push: finding out after the file has been
# rewritten leaves the keyIds on disk and not in the store, and the adapters
# restarted onto the old ones. With no BAO_TOKEN, a 15-minute operator token is
# fetched at the push instead -- the wait for the seed Job can outlast one
# fetched now -- so here it is only proven that one can be had.
LOGIN=false
if [[ "$PUSH" == true && "$DRY_RUN" != true && -z "${BAO_TOKEN:-}" ]]; then
  "$SCRIPT_DIR/openbao-login.sh" --env "$ENVIRONMENT" >/dev/null \
    || die "BAO_TOKEN is not set and no operator token could be had, and the keyIds
  have to be pushed to OpenBao. Export BAO_TOKEN (write on secret/bluedots/$ENVIRONMENT/*),
  or pass --no-push"
  LOGIN=true
fi

command -v kubectl >/dev/null || die "kubectl is not on PATH"

# ---------------------------------------------------------------- wait for it
# The Job name carries a hash of the seed document, so find it by label rather
# than by name.
info "waiting for the registry-seed Job in namespace $SEED_NS (up to ${TIMEOUT}s)"
JOB="$(kubectl -n "$SEED_NS" get jobs \
        -l app.kubernetes.io/name=registry-seed \
        -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true)"
[[ -n "$JOB" ]] || die "no registry-seed Job in $SEED_NS. The exchange release creates it;
  check: helm -n $SEED_NS status exchange"

if ! kubectl -n "$SEED_NS" wait --for=condition=complete "job/$JOB" --timeout="${TIMEOUT}s" 2>/dev/null; then
  echo >&2
  echo "The seed Job did not complete. Its log says why:" >&2
  echo "  kubectl -n $SEED_NS logs job/$JOB" >&2
  die "seeding did not finish"
fi
ok "job/$JOB complete"

# --------------------------------------------------------------- read the ids
# The Job prints one line per adapter:
#     consumer   keyId: 1-6bffc477-ee8b-47aa-a907-9b9f54e4188e
LOG="$(kubectl -n "$SEED_NS" logs "job/$JOB")"
declare -a ROLES=() OSIDS=()
while read -r role osid; do
  [[ -n "$role" ]] || continue
  ROLES+=("$role"); OSIDS+=("$osid")
done < <(printf '%s\n' "$LOG" | awk '/keyId:/ {print $1, $3}')

[[ ${#ROLES[@]} -gt 0 ]] || die "the Job completed but reported no keyIds. Its log:
$(printf '%s\n' "$LOG" | tail -20)"

info "registry assigned:"
for i in "${!ROLES[@]}"; do printf '     %-10s %s\n' "${ROLES[$i]}" "${OSIDS[$i]}"; done

# ------------------------------------------------------- write them into place
# Edited in Python rather than sed: the value being replaced is a PENDING
# sentinel containing spaces and angle brackets, and the key appears once per
# adapter under a different parent.
PY_ARGS=()
for i in "${!ROLES[@]}"; do PY_ARGS+=("${ROLES[$i]}=${OSIDS[$i]}"); done

python3 - "$SECRETS_FILE" "$DRY_RUN" "${PY_ARGS[@]}" <<'PY'
import re, sys, pathlib
path, dry = pathlib.Path(sys.argv[1]), sys.argv[2] == "true"
pairs = dict(a.split("=", 1) for a in sys.argv[3:])
text = path.read_text()
changed, unchanged, conflicts, missing = [], [], [], []
for role, osid in pairs.items():
    # keyId belongs to <role>-adapter-keys; match within that block only.
    pat = re.compile(rf"(^{re.escape(role)}-adapter-keys:\n(?:  \w+: .*\n)*?  keyId: )'([^']*)'",
                     re.M)
    m = pat.search(text)
    if not m:
        missing.append(role)
        continue
    current = m.group(2)
    if current == osid:
        # Re-run over a registry that already holds this key. The osid is
        # assigned once and cannot be reassigned -- the registry cannot update
        # a record and its delete is soft -- so this is the normal second run,
        # not a problem.
        unchanged.append(role)
        continue
    if not current.startswith("<<PENDING"):
        # Neither the sentinel nor the osid the registry just reported. Writing
        # over it would point this adapter at an identity indexed under a
        # DIFFERENT osid, and every signature it makes would be rejected by a
        # peer for reasons nothing here explains.
        conflicts.append((role, current, osid))
        continue
    text = pat.sub(lambda m: m.group(1) + f"'{osid}'", text, count=1)
    changed.append(f"{role}-adapter-keys/keyId")

for role in missing:
    print(f"  !! no keyId found under {role}-adapter-keys", file=sys.stderr)
for role, current, osid in conflicts:
    print(f"  !! {role}-adapter-keys/keyId is already {current}, but the registry "
          f"reports {osid}", file=sys.stderr)

if conflicts:
    print("", file=sys.stderr)
    print("  Refusing to overwrite. An osid is assigned once and never "
          "reassigned, so a mismatch means one of two things:", file=sys.stderr)
    print("    - the registry was rebuilt, and these adapters now have new "
          "identities. Clear the keyId back to its PENDING sentinel and "
          "re-run.", file=sys.stderr)
    print("    - this secrets file belongs to a different environment. Check "
          "--env.", file=sys.stderr)
    sys.exit(1)

if unchanged:
    print(f"  already assigned, unchanged: {', '.join(sorted(unchanged))}")
if not changed:
    print("  nothing to write")
elif dry:
    print(f"  dry run -- would update: {', '.join(changed)}")
else:
    path.write_text(text)
    print(f"  updated {len(changed)}: {', '.join(changed)}")
PY

[[ "$DRY_RUN" == true ]] && { info "dry run -- nothing pushed, nothing restarted"; exit 0; }

# ------------------------------------------------------------------ push them
if [[ "$PUSH" == true ]]; then
  # Delegated rather than repeated: manage-secrets.py is the one place that knows how
  # an OpenBao entry is named and how to reach the store. Two copies of that
  # would be two things to keep in step.
  info "pushing the adapter key secrets"
  if [[ "$LOGIN" == true ]]; then
    BAO_TOKEN="$("$SCRIPT_DIR/openbao-login.sh" --env "$ENVIRONMENT")" \
      || die "could not get an operator token for the push"
    export BAO_TOKEN
  fi
  "$SCRIPT_DIR/manage-secrets.py" push --env "$ENVIRONMENT" \
    --only "$(IFS=,; printf '%s' "${ROLES[*]/%/-adapter-keys}")"
fi

# --------------------------------------------------------------- restart them
if [[ "$RESTART" == true ]]; then
  # The adapter reads its keys once, at pod start: an init container renders the
  # config from the mounted Secret into an emptyDir. Updating the Secret does
  # not reach a running pod, so this is not optional.
  info "restarting the adapters so they re-read the Secret"
  for role in "${ROLES[@]}"; do
    ns="$ADAPTER_NS"
    if ! kubectl -n "$ns" get "deployment/${role}-adapter" >/dev/null 2>&1; then
      printf '     %s-adapter (not deployed in this mode -- skipped)\n' "$role"; continue
    fi
    kubectl -n "$ns" rollout restart "deployment/${role}-adapter" >/dev/null \
      && printf '     %s-adapter\n' "$role" \
      || printf '     %s-adapter (restart FAILED)\n' "$role"
  done
fi

cat <<EOF

Done. Each adapter now signs with a key the registry can verify.

If an adapter still fails authentication, the usual cause is a keypair that no
longer matches what was seeded -- the registry cannot update a published key and
its delete is soft, so a regenerated key means a NEW participant id, not a
repaired one. registry-seed fails loudly on that rather than letting it surface
later.
EOF
