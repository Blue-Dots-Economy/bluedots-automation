#!/usr/bin/env bash
# Runs install.sh create_image_pull_secret against a fake kubectl and checks which Secrets it writes.
set -euo pipefail
cd "$(dirname "$0")/.."
src=opentofu/aws/template/install.sh
[[ -f deploy/deploy_services.sh ]] && src=deploy/deploy_services.sh
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/$(dirname "$src")"; cp "$src" "$tmp/$src"
env="$tmp/$(dirname "$src")"
if [[ $src == deploy/* ]]; then env="$tmp/instance"; mkdir -p "$env"; : > "$env/global-values.yaml"; : > "$env/global-resources.yaml"; fi

cat > "$tmp/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
ns=""; prev=""; for a in "$@"; do [[ "$prev" == "-n" ]] && ns="$a"; prev="$a"; done
case "$*" in
  "get ns "*) for n in $FAKE_NS; do [[ "$n" == "$3" ]] && exit 0; done; exit 1;;
  "create ns "*) echo "NS $3" >> "$FAKE_LOG";;
  *"get secret "*) [[ " $FAKE_SECRETS " == *" $ns/$4 "* ]] || [[ " $FAKE_SECRETS " == *" $ns/$5 "* ]];;
  "create secret "*) { echo "CREATE ns=$ns name=$4"; for a in "$@"; do [[ "$a" == --docker-username=* || "$a" == --docker-password=* ]] && echo "ARG $a"; done; } >> "$FAKE_LOG"; echo yaml;;
  "apply -f -") cat > /dev/null;;
  "apply -n "*" -f -") body=$(cat); n=$(sed -n 's/^  name: //p' <<<"$body"); j=$(sed -n 's/^  .dockerconfigjson: //p' <<<"$body" | base64 -d)
     { echo "CREATE ns=$3 name=$n"; echo "ARG --docker-password=$(sed -E 's/.*"password":"([^"]*)".*/\1/' <<<"$j")"; } >> "$FAKE_LOG";;
esac
FAKE
chmod +x "$tmp/bin/kubectl"

fail() { echo "FAIL: $*" >&2; exit 1; }
run() { : > "$tmp/log"; rc=0; (cd "$env" && FAKE_LOG="$tmp/log" FAKE_NS="${NS:-common-services signals aggregator}" FAKE_SECRETS="${SECRETS:-}" \
  INSTANCE_DIR="$env" PATH="$tmp/bin:$PATH" bash "$tmp/$src" create_image_pull_secret "$@" >"$tmp/out" 2>&1) || rc=$?; }
created() { grep -c '^CREATE' "$tmp/log" || true; }
printf '_image_pull_secret: &image_pull_secret "my-pull"   # note\n' > "$env/global-images.yaml"

: > "$env/secrets.yaml"; run;                                   [[ $rc == 0 && $(created) == 0 ]] || fail "no login must skip"
printf 'ghcr_username: "me"  # c\nghcr_pat: ghp_abc\n' > "$env/secrets.yaml"; run
[[ $rc == 0 && $(created) == 3 ]] && ! grep -q 's3-export' "$tmp/log" || fail "login must write only the existing namespaces"
grep -q 'name=my-pull' "$tmp/log" || fail "secret name must come from _image_pull_secret"
: > "$env/secrets.yaml"; run u p s3-export ghcr-pull;           [[ $rc == 0 ]] && grep -q 'NS s3-export' "$tmp/log" || fail "explicit namespace must be created"
SECRETS="" run "" "" s3-export;                                 [[ $rc == 1 ]] || fail "no login and no Secret must fail when a namespace is given"
SECRETS="s3-export/my-pull" run "" "" s3-export;                [[ $rc == 0 && $(created) == 0 ]] || fail "no login with an existing Secret must keep it"
printf 'ghcr_username: me\nghcr_pat: UPDATE_THIS_VALUE\n' > "$env/secrets.yaml"; run
[[ $rc == 0 && $(created) == 0 ]] || fail "the UPDATE_THIS_VALUE placeholder must not be used as a token"
printf 'ghcr_username: robot$ci\nghcr_pat: "ab#cd ef"\n' > "$env/secrets.yaml"; run
grep -qxF 'ARG --docker-password=ab#cd ef' "$tmp/log" || fail "a quoted token with # and a space must be kept whole"
printf 'ghcr_username: me\nghcr_pat: ab#cdef  # real comment\n' > "$env/secrets.yaml"; run
grep -qxF 'ARG --docker-password=ab#cdef' "$tmp/log" || fail "# without a space before it is part of the value"
SECRETS="s3-export/my-pull" run u newtoken s3-export; [[ $rc == 0 && $(created) == 1 ]] && grep -qxF 'ARG --docker-password=newtoken' "$tmp/log" || fail "a new token must update an existing Secret"
: > "$env/secrets.yaml"; run u p "" alt;                        grep -q 'name=alt' "$tmp/log" || fail "the name argument must be used"
echo "image pull secret function: ALL PASSED"
