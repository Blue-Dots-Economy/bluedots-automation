#!/usr/bin/env bash
# Downloads the app configs for the network/brand in global-values.yaml into the chart files/ dirs (signals: network, consent, ns-catalogue, colleges; aggregator: consent, config, ns-catalogue.aggregator, colleges).
#   fetch-configs.sh signals    --global-values <path> [--out <dir>] [--repo <owner/name>] [--ref <ref>]
#   fetch-configs.sh aggregator --global-values <path> [--out <dir>] [--repo <owner/name>] [--ref <ref>]
#        [--config-repo <r>] [--config-ref <ref>] [--config-dir <d>] [--config-file <f>]
#        [--consent-repo <r>] [--consent-ref <ref>] [--consent-dir <d>]
# --out writes under <dir> instead of helm/. A private repo needs SCHEMAS_PAT (Contents:read).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GH_TOKEN="${SCHEMAS_PAT:-}"

usage() { awk 'NR==1{next} /^#/{print; next} {exit}' "$0"; }

CURL_OPTS=(--connect-timeout 5 --max-time 120 --speed-limit 1024 --speed-time 20
           --retry 3 --retry-max-time 90 --retry-connrefused --retry-delay 1)

# try_fetch <dest> <url>...: writes the first URL that returns content; raw URLs go through the API when SCHEMAS_PAT is set.
try_fetch() {
  local dest="$1" url fetch_url tmp rr r f auth=()
  shift
  tmp="$(mktemp "${dest}.XXXXXX")"
  [ -n "$GH_TOKEN" ] && auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github.raw")
  for url in "$@"; do
    fetch_url="$url"
    # Match the known repo+ref prefix so a ref containing '/' (release/x) is split correctly.
    [ -n "$GH_TOKEN" ] && for rr in "$REPO $REF" "$CFG_REPO $CFG_REF" "$CONSENT_REPO $CONSENT_REF"; do
      r="${rr% *}"; f="${rr#* }"
      case "$url" in "https://raw.githubusercontent.com/$r/$f/"*)
        fetch_url="https://api.github.com/repos/$r/contents/${url#"https://raw.githubusercontent.com/$r/$f/"}?ref=$f"; break ;;
      esac
    done
    if curl -fsSL "${CURL_OPTS[@]}" ${auth[@]+"${auth[@]}"} "$fetch_url" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      mv -f "$tmp" "$dest"
      echo "  <- ${url}"
      return 0
    fi
  done
  rm -f "$tmp"
  echo "ERROR: no candidate URL returned content for ${dest}:" >&2
  printf '       %s\n' "$@" >&2
  return 1
}

# fetch_optional <dest> <url>: like try_fetch for one URL, but a 404 returns 1 instead of failing the run.
fetch_optional() {
  local dest="$1" url="$2" fetch_url="$2" code tmp auth=()
  if [ -n "$GH_TOKEN" ]; then
    auth=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github.raw")
    case "$url" in "https://raw.githubusercontent.com/$REPO/$REF/"*)
      fetch_url="https://api.github.com/repos/$REPO/contents/${url#"https://raw.githubusercontent.com/$REPO/$REF/"}?ref=$REF" ;;
    esac
  fi
  tmp="$(mktemp "${dest}.XXXXXX")"
  code=$(curl -sSL "${CURL_OPTS[@]}" ${auth[@]+"${auth[@]}"} -o "$tmp" -w '%{http_code}' "$fetch_url" 2>/dev/null || true)
  if [ "$code" = 200 ] && [ -s "$tmp" ]; then
    mv -f "$tmp" "$dest"
    echo "  <- ${url}"
    return 0
  fi
  rm -f "$tmp"
  [ "$code" = 404 ] && return 1
  echo "ERROR: ${url} returned ${code:-no response}" >&2
  exit 1
}

# fetch_colleges <dir>: the one region in _college_dataset (a ConfigMap can't hold more).
fetch_colleges() {
  local file="$1/colleges-${COLLEGE_DATASET}.json"
  mkdir -p "$1"
  try_fetch "$file" "${RAW}/apps/ui/public/reference/colleges-${COLLEGE_DATASET}.json"
  if command -v jq >/dev/null 2>&1 && ! jq -e . "$file" >/dev/null 2>&1; then
    echo "ERROR: ${file} is not valid JSON" >&2
    exit 1
  fi
  echo "  colleges (${COLLEGE_DATASET}) -> ${file}"
}

# fetch_catalogue <file>: a required notification-service catalogue (all email/SMS copy), the brand's file only when a brand is set.
fetch_catalogue() {
  local dir="$OUT_ROOT/notification-service/charts/notification-service/files/catalogue" path="${NETWORK}${BRAND:+/$BRAND}/$1"
  command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required to check $1" >&2; exit 1; }
  mkdir -p "$dir"
  rm -f "$dir/$1"
  try_fetch "$dir/$1" "${RAW}/${path}" || { echo "ERROR: ${path} is required on ${REF}" >&2; exit 1; }
  jq -e '(.version|type=="string" and length>0) and (.templates|type=="array") and (.policies|type=="array")' "$dir/$1" >/dev/null \
    || { rm -f "$dir/$1"; echo "ERROR: ${path} is not a catalogue" >&2; exit 1; }
  echo "  ns catalogue -> $dir/$1"
}

# Sorted consent keys (documents, u18_documents, actions.*) of a signals consent file.
consent_key_set() {
  jq -S -r '[ (.documents // {} | keys[] | "doc." + .),
              (.u18_documents // {} | keys[] | "u18." + .),
              (.actions // {} | to_entries[] | .key as $a | (.value | keys[]) | "act." + $a + "." + .) ] | sort | .[]' "$1"
}

# brand_consent_is_complete <brand-file> <network-file>: true when the brand defines every key the network does.
brand_consent_is_complete() {
  command -v jq >/dev/null 2>&1 || return 1
  local missing
  missing="$(comm -23 <(consent_key_set "$2") <(consent_key_set "$1") 2>/dev/null)" || return 1
  [ -z "$missing" ]
}

# The aggregator needs {"audiences":…}; {"documents":…} is the signals consent picked up by mistake.
assert_aggregator_consent() {
  if ! grep -q '"audiences"' "$1"; then
    echo "ERROR: ${1} has no top-level \"audiences\" key (is it the signals consent?); check --consent-repo/--consent-dir" >&2
    return 1
  fi
  grep -q '"bulk_upload_attestation"' "$1" \
    || echo "  ⚠ consent has no 'bulk_upload_attestation'; bulk upload shows the generic label" >&2
}

# The charts fill __SUPPORT_EMAIL__ at render; some schemas files still carry these literal addresses.
normalize_support_email() {
  local lit
  for lit in support@onest.network hello@bluedotseconomy.org; do
    sed "s/${lit//./\\.}/__SUPPORT_EMAIL__/g" "$1" > "$1.tmp" && mv -f "$1.tmp" "$1"
  done
}

read_anchor() { # <file> <anchor-name>: value of a `_name: &anchor "value"` line
  grep -E "^${2}:" "$1" 2>/dev/null | head -n1 | sed -E "s/\r$//; s/^${2}:[[:space:]]*(&[A-Za-z0-9_-]+[[:space:]]*)?//; s/[[:space:]]+#.*$//; s/^[\"']//; s/[\"']$//" || true
}

TARGET="${1:-}"; shift 2>/dev/null || true
case "$TARGET" in
  signals|aggregator) ;;
  -h|--help) usage; exit 0 ;;
  *) echo "ERROR: unknown target '${TARGET}' (expected: signals | aggregator)" >&2; usage; exit 2 ;;
esac
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
GLOBAL_VALUES=""; OUT_ROOT="$REPO_ROOT/helm"
REPO="Blue-Dots-Economy/bluedots-schemas"; REF="main"
CFG_REPO="Blue-Dots-Economy/aggregator-dpg"; CFG_REF="main"; CFG_DIR="config"; CFG_FILE="aggregator.config.yaml"
CONSENT_REPO="Blue-Dots-Economy/aggregator-dpg"; CONSENT_REF="main"; CONSENT_SRC_DIR="config"
while [ $# -gt 0 ]; do
  [ "$1" = -h ] || [ "$1" = --help ] && { usage; exit 0; }
  [ $# -ge 2 ] || { echo "ERROR: $1 needs a value" >&2; exit 2; }
  case "$1" in
    --global-values) GLOBAL_VALUES="$2" ;;
    --out)           OUT_ROOT="$2" ;;
    --repo)          REPO="$2" ;;
    --ref)           REF="$2" ;;
    --config-repo)   CFG_REPO="$2" ;;
    --config-ref)    CFG_REF="$2" ;;
    --config-dir)    CFG_DIR="$2" ;;      # "" = repo root
    --config-file)   CFG_FILE="$2" ;;
    --consent-repo)  CONSENT_REPO="$2" ;;
    --consent-ref)   CONSENT_REF="$2" ;;
    --consent-dir)   CONSENT_SRC_DIR="$2" ;;  # "" = repo root
    *) echo "ERROR: unknown arg: $1" >&2; usage; exit 2 ;;
  esac
  shift 2
done

[ -f "$GLOBAL_VALUES" ] || { echo "ERROR: --global-values file not found: '${GLOBAL_VALUES}'" >&2; exit 1; }
NETWORK="$(read_anchor "$GLOBAL_VALUES" _network)"
BRAND="$(read_anchor "$GLOBAL_VALUES" _brand)"
COLLEGE_DATASET="$(read_anchor "$GLOBAL_VALUES" _college_dataset)"
COLLEGE_DATASET="${COLLEGE_DATASET:-ka}"  # same default as the charts
[ -n "$NETWORK" ] || { echo "ERROR: _network is not set in ${GLOBAL_VALUES}" >&2; exit 1; }
RAW="https://raw.githubusercontent.com/${REPO}/${REF}"
echo "fetch-configs[${TARGET}]: repo=${REPO} ref=${REF} network=${NETWORK} brand=${BRAND:-<none>}"

case "$TARGET" in
  signals)
    FILES="$OUT_ROOT/signals/charts/api/files"
    mkdir -p "$FILES/networks" "$FILES/consent"

    # network.json: the brand copy (always a full document) when a brand is set, else the network's; no fallback, a missing brand file fails.
    tmp="$WORK/network.json"
    if [ -n "$BRAND" ]; then cands=("${RAW}/${NETWORK}/${BRAND}/network.json"); else cands=("${RAW}/${NETWORK}/network.json"); fi
    try_fetch "$tmp" "${cands[@]}"
    sed -E 's/("instance_url"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"__PUBLIC_API_URL__"/' "$tmp" > "$FILES/networks/${NETWORK}.json"
    echo "  network -> $FILES/networks/${NETWORK}.json"

    mkdir -p "$FILES/config"
    if fetch_optional "$FILES/config/${NETWORK}.json" "${cands[0]%/network.json}/config.json"; then
      echo "  feature config -> $FILES/config/${NETWORK}.json"
    else
      echo "  feature config: none beside network.json on ${REF}, every feature stays off"
    fi

    # Network labels (signals-dpg#809): locales/<lang>.json beside network.json, one per language in
    # its `languages.supported` except English (the api builds English from network.json). A missing
    # file means that language shows English. Minified: the largest sets are ~400 KB pretty-printed.
    LOC_DIR="$FILES/locales/${NETWORK}"
    rm -rf "$LOC_DIR"
    langs=""
    if grep -q '"languages"' "$tmp"; then
      command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required to read languages from network.json" >&2; exit 1; }
      langs="$(jq -r '(.languages.supported // [])[] | select(test("^[a-z]{2,3}$")) | select(. != "en")' "$tmp")"
    fi
    for lang in $langs; do
      if fetch_optional "$WORK/locale-${lang}.json" "${cands[0]%/network.json}/locales/${lang}.json"; then
        mkdir -p "$LOC_DIR"
        jq -c . "$WORK/locale-${lang}.json" > "$LOC_DIR/${lang}.json" \
          || { echo "ERROR: locales/${lang}.json on ${REF} is not valid JSON" >&2; exit 1; }
        echo "  labels (${lang}) -> $LOC_DIR/${lang}.json"
      else
        echo "  labels (${lang}): none beside network.json on ${REF}, ${lang} shows English"
      fi
    done

    try_fetch "$FILES/consent/${NETWORK}.json" "${RAW}/${NETWORK}/consent.json"
    normalize_support_email "$FILES/consent/${NETWORK}.json"
    echo "  consent -> $FILES/consent/${NETWORK}.json"

    # Brand consent: a complete one replaces the network consent; a partial one ships beside it for the api to merge.
    if [ -n "$BRAND" ]; then
      brand_tmp="$WORK/brand-consent.json"
      try_fetch "$brand_tmp" "${RAW}/${NETWORK}/${BRAND}/consent.json"
      normalize_support_email "$brand_tmp"
      if brand_consent_is_complete "$brand_tmp" "$FILES/consent/${NETWORK}.json"; then
        mv -f "$brand_tmp" "$FILES/consent/${NETWORK}.json"
        rm -f "$FILES/consent/${NETWORK}.${BRAND}.json"
        echo "  brand consent (${BRAND}) is complete -> served as $FILES/consent/${NETWORK}.json"
      else
        command -v jq >/dev/null 2>&1 || echo "  ⚠ jq not found; shipping brand consent as a partial override" >&2
        mv -f "$brand_tmp" "$FILES/consent/${NETWORK}.${BRAND}.json"
        echo "  brand consent (${BRAND}) is partial -> $FILES/consent/${NETWORK}.${BRAND}.json"
      fi
    fi

    # Consent translations (signals-dpg#1277): locales/consent.<lang>.json beside the consent.json
    # that is served as the network's (the brand folder when its consent is complete), into the same
    # folder as the labels; the api reads both from locales/. Optional per language.
    consent_src="${NETWORK}"
    [ -n "$BRAND" ] && [ ! -f "$FILES/consent/${NETWORK}.${BRAND}.json" ] && consent_src="${NETWORK}/${BRAND}"
    for lang in $langs; do
      if fetch_optional "$WORK/consent-${lang}.json" "${RAW}/${consent_src}/locales/consent.${lang}.json"; then
        mkdir -p "$LOC_DIR"
        jq -c . "$WORK/consent-${lang}.json" > "$LOC_DIR/consent.${lang}.json" \
          || { echo "ERROR: locales/consent.${lang}.json on ${REF} is not valid JSON" >&2; exit 1; }
        echo "  consent (${lang}) -> $LOC_DIR/consent.${lang}.json"
      fi
    done
    # The -locales ConfigMap holds this whole folder; Kubernetes rejects one over 1 MiB at apply time.
    if [ -d "$LOC_DIR" ]; then
      loc_bytes="$(cat "$LOC_DIR"/*.json | wc -c | tr -d ' ')"
      [ "$loc_bytes" -le 1000000 ] \
        || { echo "ERROR: locales for ${NETWORK} are ${loc_bytes} bytes, over the ConfigMap limit; ship fewer languages" >&2; exit 1; }
      echo "  locales total: ${loc_bytes} bytes"
    fi

    fetch_catalogue ns-catalogue.json

    fetch_colleges "$OUT_ROOT/signals/charts/ui/files/reference"
    ;;

  aggregator)
    # Consent: brand, then network, then the repo-wide default document.
    base="https://raw.githubusercontent.com/${CONSENT_REPO}/${CONSENT_REF}${CONSENT_SRC_DIR:+/$CONSENT_SRC_DIR}"
    out="$OUT_ROOT/aggregator/files/consent/consent.json"
    mkdir -p "$(dirname "$out")"
    cands=()
    [ -n "$BRAND" ] && cands+=("${base}/${NETWORK}/${BRAND}/schemas/aggregator/consent.json")
    cands+=("${base}/${NETWORK}/schemas/aggregator/consent.json" "${base}/schemas/aggregator/consent.json")
    try_fetch "$out" "${cands[@]}"
    assert_aggregator_consent "$out"
    normalize_support_email "$out"
    echo "  consent -> ${out}"

    # aggregator.config.yaml: brand copy first, fetched as is; the chart requires it.
    base="https://raw.githubusercontent.com/${CFG_REPO}/${CFG_REF}${CFG_DIR:+/$CFG_DIR}"
    out="$OUT_ROOT/aggregator/files/network-config/aggregator.config.yaml"
    mkdir -p "$(dirname "$out")"
    cands=()
    [ -n "$BRAND" ] && cands+=("${base}/${NETWORK}/${BRAND}/${CFG_FILE}")
    cands+=("${base}/${NETWORK}/${CFG_FILE}")
    try_fetch "$out" "${cands[@]}"
    echo "  config -> ${out}"

    fetch_catalogue ns-catalogue.aggregator.json

    fetch_colleges "$OUT_ROOT/aggregator/charts/web/files/reference"
    ;;
esac

echo "fetch-configs[${TARGET}]: done."
