#!/bin/sh
# Post-import init for the (now combined, Phase B) realm:
#   1. Declare the phoneNumber/phoneNumberVerified user attributes, declare the
#      service-written identity attributes (user_id, aggregator_type,
#      decision_made, org_id, signalstack_org_id, roles) admin-only, enable
#      Unmanaged Attributes, and relax `required` on email/firstName/lastName so
#      any other custom attributes and signals' phone-only / one-word-name users
#      all persist and can log in.
#   2. org_owner realm role + manage-realm grant (org hierarchy), the user_id
#      claim mapper on aggregator-portal and campaign-manager, the roles claim
#      mapper on campaign-manager, and removal of the former aggregator_id
#      mapper from both.
#   3. Apply SMTP server config from env vars (KC needs this for email OTP + verify).
#   4. aggregator-portal client: confidential + secret sync + protocol mappers.
#   5. Acting-org claim mappers on signals-ui / aggregator-dpg / voice-dpg (§5.1
#      of signals' migration design).
#   6. Per-client login theme (signals-ui).
#   7. Sign-out settings: back-channel logout URLs on aggregator-portal and
#      signals-ui, and every Signals origin on signals-ui's post-logout list.
#
# KC 26 ignores `kc.user.profile.config` and `smtpServer` from realm import in
# some paths, so all of the above is (re-)applied via admin REST API after
# Keycloak is healthy, idempotently, on every boot — not just on first import.
#
# Merged (Phase B) from signals-dpg's own
# infra/keycloak/init/apply-user-profile.sh, which is now this script's
# superset — see that file's history for the original signals-only version.
# This is the single script that runs for the combined realm; signals-dpg's
# copy keeps serving only its own independent standalone stack.
set -eu

KC_URL="${KC_URL:-http://keycloak:8080}"
REALM="${KC_REALM:-bluedots}"
ADMIN_USER="${KC_BOOTSTRAP_ADMIN_USERNAME:-admin}"
ADMIN_PASS="${KC_BOOTSTRAP_ADMIN_PASSWORD:-admin}"
POLICY="${UNMANAGED_POLICY:-ENABLED}"

echo "[kc-init] waiting for keycloak at ${KC_URL}..."
i=0
until curl -fsS "${KC_URL}/realms/master/.well-known/openid-configuration" > /dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then
    echo "[kc-init] keycloak not reachable after 5min — aborting"
    exit 1
  fi
  sleep 5
done

echo "[kc-init] obtaining admin token..."
TOKEN=$(curl -fsS -X POST "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "username=${ADMIN_USER}" \
  -d "password=${ADMIN_PASS}" \
  -d "grant_type=password" \
  -d "client_id=admin-cli" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')

if [ -z "$TOKEN" ]; then
  echo "[kc-init] failed to obtain admin token"
  exit 1
fi

# ────────────────────────────────────────────────────────────
# 1) User profile: declare phoneNumber/phoneNumberVerified, enable Unmanaged
#    Attributes, and relax `required` on email/firstName/lastName.
#
#    Declaring phoneNumber/phoneNumberVerified explicitly (rather than relying
#    on the unmanaged policy alone) makes them first-class/searchable — the
#    migration's collision check depends on that. The unmanaged policy is the
#    belt-and-braces for every attribute not declared here.
#
#    user_id, decision_made, aggregator_type, org_id, signalstack_org_id and roles feed
#    the portal gate and token claims the apps act on (user_id, decision_made,
#    aggregator_type, signals_acting_orgs (from org_id), and roles: the
#    user's live role keys, multivalued, which the aggregator's RBAC edge reads
#    from the access token). user_id is the coordinator's users.id.
#    Only service accounts write them, through the admin API, so they are
#    declared admin-only. That is forced: any earlier declaration of those
#    names is dropped before they are appended, and the check after the PUT
#    fails the Job unless all six are admin-only.
#
#    aggregator_id is the former name of user_id. Its admin-only declaration is
#    kept while any user still stores a value, so the values never become
#    user-editable, and dropped once the aggregator's instance-upgrade
#    `remove-aggregator-id` has removed them all (the next run of this Job drops
#    it). Only a realm that still declares it is scanned.
#
#    Relaxing `required` on email/firstName/lastName: Keycloak's default
#    profile marks all three required for the `user` role, which matches
#    neither DPG's data model — signals' `user.email` is nullable and
#    phone-only identities are first-class, and a one-word name legitimately
#    has no last name. With those requirements in place VERIFY_PROFILE fires
#    on first login and parks the user on "Update Account Information" (and
#    filling in email does NOT clear it, since lastName is still missing).
#
#    `unique_by` keeps the first of each name, and the realm's existing
#    entries come first — so an already-declared attribute keeps its own
#    settings (except the four admin-only ones above).
# ────────────────────────────────────────────────────────────
PROFILE=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/users/profile" \
  -H "Authorization: Bearer ${TOKEN}")

# Counts the users that still store the former `aggregator_id` attribute.
# Only a coordinator ever got it, and every coordinator carries one of the
# registration decisions below, so only those users are read: Keycloak cannot
# search for "any value", and the realm also holds every Signals participant.
# Each user carries one decision, so no user is counted twice. Prints the
# count; returns non-zero when a page cannot be read.
AGGREGATOR_DECISIONS="pending invited approved rejected"
count_stored_aggregator_id() {
  page=100
  total=0
  for decision in $AGGREGATOR_DECISIONS; do
    first=0
    while :; do
      batch=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/users?q=decision_made:${decision}&first=${first}&max=${page}&briefRepresentation=false" \
        -H "Authorization: Bearer ${TOKEN}") || return 1
      n=$(printf '%s' "$batch" | jq 'length')
      c=$(printf '%s' "$batch" | jq '[.[] | select(((.attributes // {}).aggregator_id // []) | length > 0)] | length')
      total=$((total + c))
      [ "$n" -lt "$page" ] && break
      first=$((first + page))
    done
  done
  echo "$total"
}

KEEP_AGGREGATOR_ID=false
if [ "$(printf '%s' "$PROFILE" | jq '[.attributes[]? | select(.name == "aggregator_id")] | length')" -gt 0 ]; then
  if STORED_AGG=$(count_stored_aggregator_id); then
    if [ "$STORED_AGG" -gt 0 ]; then
      KEEP_AGGREGATOR_ID=true
      echo "[kc-init] ${STORED_AGG} user(s) still store aggregator_id — keeping its admin-only declaration until instance-upgrade remove-aggregator-id has run"
    else
      echo "[kc-init] no user stores aggregator_id — dropping its declaration"
    fi
  else
    KEEP_AGGREGATOR_ID=true
    echo "[kc-init] could not count users storing aggregator_id — keeping its admin-only declaration"
  fi
fi

UPDATED=$(printf '%s' "$PROFILE" | jq --arg policy "$POLICY" --argjson keepAgg "$KEEP_AGGREGATOR_ID" '
  def relax:
    if (.name == "email" or .name == "firstName" or .name == "lastName")
    then del(.required)
    else . end;

  def admin_only: ["aggregator_id", "user_id", "decision_made", "aggregator_type", "org_id", "signalstack_org_id", "roles"];

  .unmanagedAttributePolicy = $policy
  | .attributes = (
      ([(.attributes // [])[] | select(.name as $n | admin_only | index($n) | not)]
      + (if $keepAgg then [{ name: "aggregator_id", displayName: "Aggregator id", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: false }] else [] end)
      + [
        { name: "user_id", displayName: "User id", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: false },
        { name: "decision_made", displayName: "Registration decision", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: false },
        { name: "aggregator_type", displayName: "Profile types", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: true },
        { name: "org_id", displayName: "Organisation id", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: false },
        { name: "signalstack_org_id", displayName: "Signals organisation id", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: false },
        { name: "roles", displayName: "Roles", permissions: { view: ["admin"], edit: ["admin"] }, multivalued: true },
        {
          name: "phoneNumber",
          displayName: "Phone Number",
          permissions: { view: ["admin", "user"], edit: ["admin", "user"] },
          multivalued: false
        },
        {
          name: "phoneNumberVerified",
          displayName: "Phone Number Verified",
          permissions: { view: ["admin", "user"], edit: ["admin", "user"] },
          multivalued: false
        }
      ]) | unique_by(.name) | map(relax)
    )
  ')

HTTP=$(curl -s -o /tmp/up-resp.json -w "%{http_code}" -X PUT \
  "${KC_URL}/admin/realms/${REALM}/users/profile" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  --data "${UPDATED}")

if [ "$HTTP" != "200" ]; then
  echo "[kc-init] user-profile PUT failed: HTTP ${HTTP}"
  cat /tmp/up-resp.json || true
  exit 1
fi

# Verify rather than trust — a write that looks fine has silently no-op'd
# before (KC 26 ignoring kc.user.profile.config from realm import is exactly
# that failure mode).
VERIFY=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/users/profile" \
  -H "Authorization: Bearer ${TOKEN}")
HAS_PHONE=$(printf '%s' "$VERIFY" | jq -r '[.attributes[]? | select(.name == "phoneNumber")] | length')
GOT_POLICY=$(printf '%s' "$VERIFY" | jq -r '.unmanagedAttributePolicy // "unset"')
STILL_REQUIRED=$(printf '%s' "$VERIFY" | jq -r '[.attributes[]? | select(.name == "email" or .name == "firstName" or .name == "lastName") | select(has("required")) | .name] | join(",")')

ADMIN_ONLY=$(printf '%s' "$VERIFY" | jq -r '[.attributes[]? | select(.name as $n | ["user_id", "decision_made", "aggregator_type", "org_id", "signalstack_org_id", "roles"] | index($n)) | select(.permissions.edit == ["admin"] and .permissions.view == ["admin"]) | .name] | unique | length')

echo "[kc-init] unmanagedAttributePolicy=${GOT_POLICY} phoneNumber declared=${HAS_PHONE} admin-only identity attributes=${ADMIN_ONLY}/6"

if [ "${ADMIN_ONLY:-0}" -lt 6 ]; then
  echo "[kc-init] user_id / decision_made / aggregator_type / org_id / signalstack_org_id / roles are not all declared admin-only"
  exit 1
fi
if [ "$KEEP_AGGREGATOR_ID" = "true" ] && [ "$(printf '%s' "$VERIFY" | jq -r '[.attributes[]? | select(.name == "aggregator_id") | select(.permissions.edit == ["admin"] and .permissions.view == ["admin"])] | length')" -lt 1 ]; then
  echo "[kc-init] aggregator_id is still stored but not declared admin-only"
  exit 1
fi

TYPE_MULTI=$(printf '%s' "$VERIFY" | jq -r '[.attributes[]? | select(.name == "aggregator_type" and .multivalued == true)] | length')
if [ "${TYPE_MULTI:-0}" -lt 1 ]; then
  echo "[kc-init] aggregator_type is not multivalued — coordinators would be limited to one profile type"
  exit 1
fi

if [ "${HAS_PHONE:-0}" -lt 1 ]; then
  echo "[kc-init] phoneNumber is still not declared — OTP login would silently fail"
  exit 1
fi

if [ -n "$STILL_REQUIRED" ]; then
  echo "[kc-init] still required for role user: ${STILL_REQUIRED}"
  echo "[kc-init] phone-only users and one-word names would be parked on the"
  echo "[kc-init] 'Update Account Information' screen at first login"
  exit 1
fi
echo "[kc-init] email/firstName/lastName optional — phone-only login is viable"

# ────────────────────────────────────────────────────────────
# 1b) org hierarchy: org_owner realm role + service-account grant
#
# realm.json is only consulted on first import, so these are re-applied
# idempotently here for realms that already exist in postgres. Both are
# required before ORG_HIERARCHY_ENABLED=true, and harmless when it is off:
#   - org_owner realm role: assigned to the org-owner user at org approval.
#   - aggregator-api service account needs realm-management:manage-realm
#     (in addition to manage-users) to create/manage the org's KC group.
# Placed before the SMTP early-exit below so they always run.
# ────────────────────────────────────────────────────────────
API_CLIENT_ID="${API_CLIENT_ID:-aggregator-api}"

# --- 1b-i. ensure org_owner realm role exists ---
ROLE_HTTP=$(curl -s -o /dev/null -w "%{http_code}" \
  "${KC_URL}/admin/realms/${REALM}/roles/org_owner" -H "Authorization: Bearer ${TOKEN}")
if [ "$ROLE_HTTP" = "200" ]; then
  echo "[kc-init] realm role 'org_owner' already present — skip"
else
  HTTP=$(curl -s -o /tmp/role-resp.json -w "%{http_code}" -X POST \
    "${KC_URL}/admin/realms/${REALM}/roles" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data '{"name":"org_owner","description":"Parent-org owner (org hierarchy). Assigned to the org-owner user at org approval."}')
  if [ "$HTTP" = "201" ]; then
    echo "[kc-init] realm role 'org_owner' created"
  else
    echo "[kc-init] realm role 'org_owner' create FAILED: HTTP ${HTTP}"
    cat /tmp/role-resp.json || true
  fi
fi

# --- 1b-ii. grant realm-management:manage-realm to the API service account ---
API_UUID=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${API_CLIENT_ID}" \
  -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')
RM_UUID=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=realm-management" \
  -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')
if [ -z "$API_UUID" ] || [ -z "$RM_UUID" ]; then
  echo "[kc-init] '${API_CLIENT_ID}' or realm-management client not found — skip manage-realm grant"
else
  SA_UID=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${API_UUID}/service-account-user" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.id // empty')
  HAS_MR=$(curl -fsS \
    "${KC_URL}/admin/realms/${REALM}/users/${SA_UID}/role-mappings/clients/${RM_UUID}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '[.[] | select(.name == "manage-realm")] | length')
  if [ -z "$SA_UID" ]; then
    echo "[kc-init] service-account user for '${API_CLIENT_ID}' not found — skip manage-realm grant"
  elif [ "${HAS_MR:-0}" -gt 0 ]; then
    echo "[kc-init] service account already has realm-management:manage-realm — skip"
  else
    MR_ROLE=$(curl -fsS \
      "${KC_URL}/admin/realms/${REALM}/clients/${RM_UUID}/roles/manage-realm" \
      -H "Authorization: Bearer ${TOKEN}")
    HTTP=$(curl -s -o /tmp/mr-resp.json -w "%{http_code}" -X POST \
      "${KC_URL}/admin/realms/${REALM}/users/${SA_UID}/role-mappings/clients/${RM_UUID}" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      --data "[${MR_ROLE}]")
    if [ "$HTTP" = "204" ] || [ "$HTTP" = "200" ]; then
      echo "[kc-init] granted realm-management:manage-realm to '${API_CLIENT_ID}' service account"
    else
      echo "[kc-init] manage-realm grant FAILED: HTTP ${HTTP}"
      cat /tmp/mr-resp.json || true
    fi
  fi
fi

# ────────────────────────────────────────────────────────────
# 1c) user_id and roles claim mappers
#
# `user_id` is the coordinator's users.id, the only id the apps read. Both
# clients map it, and the mapper of its former name, `aggregator_id`, is
# removed from both. `roles` is mapped on campaign-manager for the RBAC edge.
# Applied here for realms that already exist; realm.json covers a first
# import. Placed before the SMTP early-exit so it always runs. A failed lookup,
# create or delete fails the Job; a client the realm does not have is skipped.
# ────────────────────────────────────────────────────────────
ensure_claim_mapper() {
  target_client="$1"
  claim="$2"
  multivalued="${3:-false}"
  # curl runs on its own: piped into jq, a failed lookup would read as "not found".
  clients=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${target_client}" \
    -H "Authorization: Bearer ${TOKEN}") || {
    echo "[kc-init] ${target_client}: client lookup FAILED — ${claim} mapper not checked"
    return 1
  }
  client_uuid=$(printf '%s' "$clients" | jq -r '.[0].id // empty')
  if [ -z "$client_uuid" ]; then
    echo "[kc-init] client '${target_client}' not found — skipping ${claim} mapper"
    return 0
  fi
  mappers=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models" \
    -H "Authorization: Bearer ${TOKEN}") || {
    echo "[kc-init] ${target_client}: mapper lookup FAILED — ${claim} mapper not checked"
    return 1
  }
  existing=$(printf '%s' "$mappers" | jq -r --arg n "$claim" '[.[] | select(.name == $n)] | length')
  if [ "${existing:-0}" -gt 0 ]; then
    echo "[kc-init] ${target_client}: ${claim} mapper already present — skip"
    return 0
  fi
  body=$(jq -n --arg claim "$claim" --arg multivalued "$multivalued" '{
    name: $claim,
    protocol: "openid-connect",
    protocolMapper: "oidc-usermodel-attribute-mapper",
    consentRequired: false,
    config: {
      "user.attribute": $claim,
      "claim.name": $claim,
      "jsonType.label": "String",
      "id.token.claim": "false",
      "access.token.claim": "true",
      "userinfo.token.claim": "false",
      "multivalued": $multivalued,
      "aggregate.attrs": "false"
    }
  }')
  http=$(curl -s -o /tmp/kc-claim-mapper-resp.json -w "%{http_code}" -X POST \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data "$body")
  if [ "$http" = "201" ]; then
    echo "[kc-init] ${target_client}: ${claim} mapper created"
  else
    echo "[kc-init] ${target_client}: ${claim} mapper create FAILED: HTTP ${http}"
    cat /tmp/kc-claim-mapper-resp.json || true
    return 1
  fi
}

ensure_claim_mapper aggregator-portal user_id
ensure_claim_mapper campaign-manager user_id
ensure_claim_mapper campaign-manager roles true

remove_aggregator_id_mapper() {
  target_client="$1"
  # curl runs on its own: piped into jq, a failed lookup would read as "not found".
  clients=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${target_client}" \
    -H "Authorization: Bearer ${TOKEN}") || {
    echo "[kc-init] ${target_client}: client lookup FAILED — aggregator_id mapper not checked"
    return 1
  }
  client_uuid=$(printf '%s' "$clients" | jq -r '.[0].id // empty')
  if [ -z "$client_uuid" ]; then
    echo "[kc-init] client '${target_client}' not found — skipping aggregator_id mapper removal"
    return 0
  fi
  mappers=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models" \
    -H "Authorization: Bearer ${TOKEN}") || {
    echo "[kc-init] ${target_client}: mapper lookup FAILED — aggregator_id mapper not checked"
    return 1
  }
  mapper_id=$(printf '%s' "$mappers" | jq -r '[.[] | select(.name == "aggregator_id")][0].id // empty')
  if [ -z "$mapper_id" ]; then
    echo "[kc-init] ${target_client}: no aggregator_id mapper — skip"
    return 0
  fi
  http=$(curl -s -o /tmp/kc-agg-id-resp.json -w "%{http_code}" -X DELETE \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models/${mapper_id}" \
    -H "Authorization: Bearer ${TOKEN}")
  if [ "$http" = "204" ]; then
    echo "[kc-init] ${target_client}: aggregator_id mapper removed"
  else
    echo "[kc-init] ${target_client}: aggregator_id mapper delete FAILED: HTTP ${http}"
    cat /tmp/kc-agg-id-resp.json || true
    return 1
  fi
}

remove_aggregator_id_mapper aggregator-portal
remove_aggregator_id_mapper campaign-manager

# ────────────────────────────────────────────────────────────
# Phone default region: the country a number typed without a code is read in.
# ────────────────────────────────────────────────────────────
REGION="${PHONE_DEFAULT_REGION:-IN}"
# Keycloak drops every realm attribute missing from a PUT's `attributes`, so send them all.
REALM_REP=$(curl -fsS "${KC_URL}/admin/realms/${REALM}" -H "Authorization: Bearer ${TOKEN}") || {
  echo "[kc-init] realm read FAILED — phoneDefaultRegion not set"
  exit 1
}
if [ "$(printf '%s' "$REALM_REP" | jq -r '.attributes.phoneDefaultRegion // empty')" = "$REGION" ]; then
  echo "[kc-init] phoneDefaultRegion=${REGION} (unchanged)"
else
  ATTRS=$(printf '%s' "$REALM_REP" | jq -c --arg r "$REGION" '{attributes: ((.attributes // {}) + {phoneDefaultRegion: $r})}')
  HTTP=$(curl -s -o /tmp/region-resp.json -w "%{http_code}" -X PUT \
    "${KC_URL}/admin/realms/${REALM}" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data "${ATTRS}")
  if [ "$HTTP" != "204" ] && [ "$HTTP" != "200" ]; then
    echo "[kc-init] phoneDefaultRegion PUT failed: HTTP ${HTTP}"
    cat /tmp/region-resp.json || true
    exit 1
  fi
  echo "[kc-init] phoneDefaultRegion=${REGION}"
fi

# ────────────────────────────────────────────────────────────────────────────
# 5) Acting-org claim mappers (§5.1 of signals' migration design; merged in
#    from signals-dpg's own apply-user-profile.sh, Phase B)
#
# Same reason as everything above: the realm JSON is only consulted on FIRST
# import, so a realm that already exists in Keycloak's database never picks up
# newly-added protocol mappers. Re-applied here idempotently.
#
# The claim is `signals_acting_orgs`: the organisation ids a caller may name in
# `x-acting-org-id`. `signals-api` gets none: it is the admin/provisioning
# client, not an acting-org caller. Runs before the SMTP early exit, so an
# instance with no SMTP host still gets these mappers.
# ────────────────────────────────────────────────────────────────────────────

ensure_acting_org_mapper() {
  target_client="$1"
  mapper_json="$2"

  client_uuid=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${target_client}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')

  if [ -z "$client_uuid" ]; then
    echo "[kc-init] client '${target_client}' not found — skipping acting-org mapper"
    return 0
  fi

  # Matched by the mapper's own name, so the same helper adds the
  # signals-api audience mapper too. A mapper whose config differs is updated.
  mapper_name=$(printf '%s' "$mapper_json" | jq -r '.name')
  mappers=$(curl -fsS \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models" \
    -H "Authorization: Bearer ${TOKEN}") || {
    echo "[kc-init] ${target_client}: mapper lookup FAILED — ${mapper_name} mapper not checked"
    return 1
  }
  existing=$(printf '%s' "$mappers" | jq -c --arg n "$mapper_name" '[.[] | select(.name == $n)][0] // empty')

  if [ -n "$existing" ]; then
    updated=$(printf '%s' "$existing" | jq -c --argjson want "$mapper_json" '
      . as $have
      | ($have + $want + { config: ($have.config + $want.config) })
      | if . == $have then empty else . end')
    if [ -z "$updated" ]; then
      echo "[kc-init] ${target_client}: ${mapper_name} mapper up to date — skip"
      return 0
    fi
    mapper_id=$(printf '%s' "$existing" | jq -r '.id')
    http=$(curl -s -o /tmp/kc-mapper-resp.json -w "%{http_code}" -X PUT \
      "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models/${mapper_id}" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      --data "${updated}")
    if [ "$http" = "204" ]; then
      echo "[kc-init] ${target_client}: ${mapper_name} mapper updated"
      return 0
    fi
    echo "[kc-init] ${target_client}: ${mapper_name} mapper update FAILED: HTTP ${http}"
    cat /tmp/kc-mapper-resp.json || true
    return 1
  fi

  http=$(curl -s -o /tmp/kc-mapper-resp.json -w "%{http_code}" -X POST \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}/protocol-mappers/models" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data "${mapper_json}")

  if [ "$http" = "201" ]; then
    echo "[kc-init] ${target_client}: ${mapper_name} mapper created"
  else
    echo "[kc-init] ${target_client}: mapper create FAILED: HTTP ${http}"
    cat /tmp/kc-mapper-resp.json || true
    return 1
  fi
}

# Human tokens: the coordinator's organisation (`organisations.id`), which the
# aggregator API writes to the `org_id` user attribute. A Signals participant has
# no such attribute, so the claim is omitted.
ensure_acting_org_mapper signals-ui '{
  "name": "signals_acting_orgs",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-usermodel-attribute-mapper",
  "consentRequired": false,
  "config": {
    "user.attribute": "org_id",
    "claim.name": "signals_acting_orgs",
    "jsonType.label": "String",
    "id.token.claim": "false",
    "access.token.claim": "true",
    "userinfo.token.claim": "false",
    "multivalued": "false",
    "aggregate.attrs": "false"
  }
}'

# Service clients: a wildcard grant, preserving today's platform-wide reach for
# the integrating DPGs as an explicit, auditable grant. TODO(§5.1, Phase D):
# replace with an enumerated org list once the set each DPG legitimately
# serves is known.
for svc in aggregator-dpg voice-dpg; do
  ensure_acting_org_mapper "$svc" '{
    "name": "signals_acting_orgs",
    "protocol": "openid-connect",
    "protocolMapper": "oidc-hardcoded-claim-mapper",
    "consentRequired": false,
    "config": {
      "claim.name": "signals_acting_orgs",
      "claim.value": "*",
      "jsonType.label": "String",
      "id.token.claim": "false",
      "access.token.claim": "true",
      "access.tokenResponse.claim": "false"
    }
  }'
done

# aggregator-portal: aggregator-dpg forwards the coordinator's portal token to
# Signals, which needs `signals-api` in `aud` and the coordinator's single org
# in `signals_acting_orgs` (aggregator-dpg#1279). Same source attribute as
# signals-ui above.
ensure_acting_org_mapper aggregator-portal '{
  "name": "signals-api-audience",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-audience-mapper",
  "consentRequired": false,
  "config": {
    "included.client.audience": "signals-api",
    "id.token.claim": "false",
    "access.token.claim": "true"
  }
}'
ensure_acting_org_mapper aggregator-portal '{
  "name": "signals_acting_orgs",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-usermodel-attribute-mapper",
  "consentRequired": false,
  "config": {
    "user.attribute": "org_id",
    "claim.name": "signals_acting_orgs",
    "jsonType.label": "String",
    "id.token.claim": "false",
    "access.token.claim": "true",
    "userinfo.token.claim": "false",
    "multivalued": "false",
    "aggregate.attrs": "false"
  }
}'

echo "[kc-init] acting-org claim mappers ready."

# ---------------------------------------------------------------------------
# exchange-adapter client (R2.6): the Exchange Adapter's token for signals and
# signals-search. realm.json carries it, but realm.json is read only on the
# first import, so an existing realm gets it here; its secret follows
# EXCHANGE_ADAPTER_CLIENT_SECRET on every run.
# ---------------------------------------------------------------------------
if [ -n "${EXCHANGE_ADAPTER_CLIENT_SECRET:-}" ]; then
  EA_UUID=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=exchange-adapter" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')
  if [ -z "$EA_UUID" ]; then
    EA_BODY=$(jq -n --arg s "$EXCHANGE_ADAPTER_CLIENT_SECRET" '{
      clientId: "exchange-adapter",
      name: "Exchange Adapter (service auth into signals)",
      enabled: true, publicClient: false, clientAuthenticatorType: "client-secret", secret: $s,
      directAccessGrantsEnabled: false, standardFlowEnabled: false, implicitFlowEnabled: false,
      serviceAccountsEnabled: true, attributes: {"use.refresh.tokens": "false"},
      protocolMappers: [{
        name: "signals-api-audience", protocol: "openid-connect",
        protocolMapper: "oidc-audience-mapper", consentRequired: false,
        config: {"included.client.audience": "signals-api", "id.token.claim": "false", "access.token.claim": "true"}
      }]
    }')
    http=$(curl -s -o /tmp/kc-exchange-adapter.json -w "%{http_code}" -X POST \
      "${KC_URL}/admin/realms/${REALM}/clients" \
      -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" --data "${EA_BODY}")
    if [ "$http" = "201" ]; then
      echo "[kc-init] exchange-adapter client created"
    else
      echo "[kc-init] exchange-adapter client create FAILED: HTTP ${http}"
      cat /tmp/kc-exchange-adapter.json || true
    fi
  else
    EA_REP=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${EA_UUID}" -H "Authorization: Bearer ${TOKEN}" \
      | jq --arg s "$EXCHANGE_ADAPTER_CLIENT_SECRET" '.secret = $s')
    http=$(curl -s -o /tmp/kc-exchange-adapter.json -w "%{http_code}" -X PUT \
      "${KC_URL}/admin/realms/${REALM}/clients/${EA_UUID}" \
      -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" --data "${EA_REP}")
    if [ "$http" = "204" ] || [ "$http" = "200" ]; then
      echo "[kc-init] exchange-adapter client: secret synced"
    else
      echo "[kc-init] exchange-adapter client update FAILED: HTTP ${http}"
      cat /tmp/kc-exchange-adapter.json || true
    fi
  fi
else
  echo "[kc-init] EXCHANGE_ADAPTER_CLIENT_SECRET empty: exchange-adapter client left as it is"
fi

# ────────────────────────────────────────────────────────────
# 2) SMTP server config
# ────────────────────────────────────────────────────────────
if [ -z "${SMTP_HOST:-}" ]; then
  echo "[kc-init] SMTP_HOST empty — skipping smtpServer config"
  exit 0
fi

# Derive starttls/ssl from SMTP_SECURE + port. Gmail 587 → starttls. 465 → ssl.
SSL="false"
STARTTLS="false"
case "${SMTP_PORT:-587}" in
  465) SSL="true" ;;
  587) STARTTLS="true" ;;
  *) [ "${SMTP_SECURE:-false}" = "true" ] && SSL="true" ;;
esac
AUTH="false"
[ -n "${SMTP_USER:-}" ] && AUTH="true"

# Build smtpServer JSON. Escape password spaces by JSON-encoding via sh.
SMTP_JSON=$(cat <<EOF
{
  "host": "${SMTP_HOST}",
  "port": "${SMTP_PORT:-587}",
  "from": "${SMTP_FROM:-no-reply@example.com}",
  "fromDisplayName": "${SMTP_FROM_DISPLAY:-Aggregator}",
  "ssl": "${SSL}",
  "starttls": "${STARTTLS}",
  "auth": "${AUTH}",
  "user": "${SMTP_USER:-}",
  "password": "${SMTP_PASSWORD:-}"
}
EOF
)

# Fetch full realm rep, splice in smtpServer, PUT back.
REALM_REP=$(curl -fsS "${KC_URL}/admin/realms/${REALM}" -H "Authorization: Bearer ${TOKEN}")

# Use python (available in curl image? no — curlimages is alpine sh). Use jq if present, else fallback sed.
if command -v jq > /dev/null 2>&1; then
  UPDATED_REALM=$(echo "$REALM_REP" | jq --argjson s "$SMTP_JSON" '.smtpServer = $s')
else
  # crude splice: remove existing smtpServer block then inject after opening brace
  STRIPPED=$(echo "$REALM_REP" | sed -E 's/,?"smtpServer":\{[^}]*\}//')
  UPDATED_REALM=$(echo "$STRIPPED" | sed 's/^{/{"smtpServer":'"$(echo "$SMTP_JSON" | tr -d '\n' | tr -s ' ')"',/')
fi

HTTP=$(curl -s -o /tmp/smtp-resp.json -w "%{http_code}" -X PUT \
  "${KC_URL}/admin/realms/${REALM}" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  --data "${UPDATED_REALM}")

if [ "$HTTP" != "204" ] && [ "$HTTP" != "200" ]; then
  echo "[kc-init] smtpServer PUT failed: HTTP ${HTTP}"
  cat /tmp/smtp-resp.json || true
  exit 1
fi

echo "[kc-init] smtpServer configured: ${SMTP_HOST}:${SMTP_PORT:-587} (ssl=${SSL} starttls=${STARTTLS} auth=${AUTH})"

# ────────────────────────────────────────────────────────────
# 3) aggregator-portal client: enforce confidential + mappers
#
# realm.json is only consulted on first realm import. When the realm
# already exists in postgres (e.g. an upgrade from a pre-merge stack),
# any changes to client config or protocolMappers in realm.json are NOT
# applied automatically. This block re-applies them idempotently on
# every boot:
#   - publicClient=false + clientAuthenticatorType=client-secret
#   - client secret = $OIDC_CLIENT_SECRET (must match the BFF env var)
#   - protocol mappers for decision_made + phone_number (required by
#     requireApproved middleware on the API), roles, and aggregator_type
#     (multivalued: the profile types a coordinator serves)
# ────────────────────────────────────────────────────────────

PORTAL_CLIENT_ID="${PORTAL_CLIENT_ID:-aggregator-portal}"

# Use jq — the alpine entrypoint installs it. A greedy sed match here would
# pick up the LAST `id` field in the JSON (a protocolMapper UUID), not the
# client UUID, and the next call would 404.
PORTAL_UUID=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${PORTAL_CLIENT_ID}" \
  -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')

if [ -z "$PORTAL_UUID" ]; then
  echo "[kc-init] portal client '${PORTAL_CLIENT_ID}' not found — skip client/mapper reconcile"
else
  # --- 3a. publicClient + secret ----------------------------------------
  if [ -n "${OIDC_CLIENT_SECRET:-}" ]; then
    PORTAL_REP=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}" \
      -H "Authorization: Bearer ${TOKEN}")
    if command -v jq > /dev/null 2>&1; then
      UPDATED_PORTAL=$(echo "$PORTAL_REP" | jq --arg s "$OIDC_CLIENT_SECRET" \
        '.publicClient = false | .clientAuthenticatorType = "client-secret" | .secret = $s')
    else
      # fallback: jq is installed by the keycloak-init entrypoint, so this
      # branch is defensive — we just leave the client config alone.
      UPDATED_PORTAL=""
    fi
    if [ -n "$UPDATED_PORTAL" ]; then
      HTTP=$(curl -s -o /tmp/portal-resp.json -w "%{http_code}" -X PUT \
        "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        --data "${UPDATED_PORTAL}")
      if [ "$HTTP" = "204" ] || [ "$HTTP" = "200" ]; then
        echo "[kc-init] portal client: publicClient=false, secret synced from OIDC_CLIENT_SECRET"
      else
        echo "[kc-init] portal client update FAILED: HTTP ${HTTP}"
        cat /tmp/portal-resp.json || true
      fi
    fi
  else
    echo "[kc-init] OIDC_CLIENT_SECRET empty — leaving portal client publicClient/secret untouched"
  fi

  # --- 3b. protocol mappers --------------------------------------------
  ensure_mapper() {
    mapper_name="$1"
    user_attr="$2"
    claim_name="$3"
    userinfo_claim="$4"
    # Optional 5th argument: a multivalued attribute becomes a JSON array claim.
    multivalued="${5:-false}"
    existing=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}/protocol-mappers/models" \
      -H "Authorization: Bearer ${TOKEN}" \
      | jq -r --arg n "${mapper_name}" '[.[] | select(.name == $n)] | length')
    if [ "$existing" -gt 0 ]; then
      echo "[kc-init] mapper '${mapper_name}' already present — skip"
      return 0
    fi
    PAYLOAD=$(cat <<EOF
{
  "name": "${mapper_name}",
  "protocol": "openid-connect",
  "protocolMapper": "oidc-usermodel-attribute-mapper",
  "consentRequired": false,
  "config": {
    "user.attribute": "${user_attr}",
    "claim.name": "${claim_name}",
    "jsonType.label": "String",
    "id.token.claim": "false",
    "access.token.claim": "true",
    "userinfo.token.claim": "${userinfo_claim}",
    "multivalued": "${multivalued}",
    "aggregate.attrs": "false"
  }
}
EOF
)
    HTTP=$(curl -s -o /tmp/mapper-resp.json -w "%{http_code}" \
      -X POST "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}/protocol-mappers/models" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      --data "${PAYLOAD}")
    if [ "$HTTP" = "201" ]; then
      echo "[kc-init] mapper '${mapper_name}' created"
    else
      echo "[kc-init] mapper '${mapper_name}' create FAILED: HTTP ${HTTP}"
      cat /tmp/mapper-resp.json || true
    fi
  }

  ensure_mapper "decision_made" "decision_made" "decision_made" "false"
  ensure_mapper "phone_number"  "phoneNumber"   "phone_number"  "true"
  # The aggregator's RBAC edge decides route permissions from this claim
  # (aggregator-dpg docs/rbac/rbac-edge-enforcement.md). Access token only.
  ensure_mapper "roles"         "roles"         "roles"         "false" "true"

  # A coordinator can serve several profile types, so the aggregator reads
  # aggregator_type as a JSON array claim. ensure_mapper never edits an
  # existing mapper, and realms created earlier have it single-valued, so the
  # switch below updates it in place. A no-op when it is already multivalued.
  # Exits non-zero on any failure, because a single-valued or missing claim
  # limits every coordinator to one profile type.
  ensure_mapper_multivalued() {
    mapper_name="$1"
    mapper=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}/protocol-mappers/models" \
      -H "Authorization: Bearer ${TOKEN}" \
      | jq -c --arg n "${mapper_name}" '[.[] | select(.name == $n)][0] // empty')
    if [ -z "$mapper" ]; then
      echo "[kc-init] mapper '${mapper_name}' absent after create — the claim would be missing"
      exit 1
    fi
    if [ "$(printf '%s' "$mapper" | jq -r '.config.multivalued')" = "true" ]; then
      echo "[kc-init] mapper '${mapper_name}' already multivalued — skip"
      return 0
    fi
    mapper_id=$(printf '%s' "$mapper" | jq -r '.id')
    resp=$(mktemp)
    HTTP=$(curl -s -o "$resp" -w "%{http_code}" \
      -X PUT "${KC_URL}/admin/realms/${REALM}/clients/${PORTAL_UUID}/protocol-mappers/models/${mapper_id}" \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$(printf '%s' "$mapper" | jq -c '.config.multivalued = "true"')")
    if [ "$HTTP" = "204" ]; then
      echo "[kc-init] mapper '${mapper_name}' switched to multivalued"
      rm -f "$resp"
    else
      echo "[kc-init] mapper '${mapper_name}' multivalued switch FAILED: HTTP ${HTTP}"
      cat "$resp" || true
      rm -f "$resp"
      exit 1
    fi
  }
  ensure_mapper "aggregator_type" "aggregator_type" "aggregator_type" "false" "true"
  ensure_mapper_multivalued "aggregator_type"
fi

# ---------------------------------------------------------------------------
# Offline sessions (aggregator-dpg#1278): a coordinator's offline token is
# stored with a bulk job and refreshed by the worker. Bound how long such a
# session lives, and keep refresh tokens unrotated so a stored token stays
# usable. Realm import sets these on a fresh realm; this sets them on an
# existing one. Only the four fields are sent.
# ---------------------------------------------------------------------------
OFFLINE_HTTP=$(curl -s -o /tmp/kc-offline-resp.json -w "%{http_code}" -X PUT \
  "${KC_URL}/admin/realms/${REALM}" \
  -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
  -d '{"offlineSessionIdleTimeout":259200,"offlineSessionMaxLifespanEnabled":true,"offlineSessionMaxLifespan":2592000,"revokeRefreshToken":false}')
if [ "${OFFLINE_HTTP}" != "204" ]; then
  echo "[kc-init] offline session limits PUT failed: HTTP ${OFFLINE_HTTP}"
  cat /tmp/kc-offline-resp.json
  exit 1
fi
echo "[kc-init] offline session limits set (idle 3d, max 30d)."

# ────────────────────────────────────────────────────────────────────────────
# 6) Per-client login theme
#
# `loginTheme` is a REALM-level setting, and since the Phase B merge one realm
# serves both DPGs — so both apps rendered the same login page and signals
# visitors were shown the aggregator's title and hero copy. Keycloak's
# per-client `login_theme` attribute is the override.
#
# Set here as well as in the realm JSON for the usual reason: the JSON is only
# read on FIRST import, so realms already in Postgres would never pick it up.
#
# aggregator-portal needs no entry — the realm default `otp` is already its
# theme. Only the override is applied.
# ────────────────────────────────────────────────────────────────────────────

ensure_login_theme() {
  target_client="$1"
  theme_name="$2"

  client_uuid=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${target_client}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')

  if [ -z "$client_uuid" ]; then
    echo "[kc-init] client '${target_client}' not found — skipping login theme"
    return 0
  fi

  current=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.attributes.login_theme // empty')

  if [ "$current" = "$theme_name" ]; then
    echo "[kc-init] ${target_client}: login theme already '${theme_name}' — skip"
    return 0
  fi

  # Merge into the existing attributes rather than PUTting a bare object — the
  # client already carries pkce.code.challenge.method and
  # post.logout.redirect.uris, and dropping those would break its login and
  # logout flows.
  curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" \
    | jq --arg theme "$theme_name" '.attributes.login_theme = $theme' \
    > /tmp/kc-client-theme.json

  http=$(curl -s -o /tmp/kc-theme-resp.json -w "%{http_code}" -X PUT \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data @/tmp/kc-client-theme.json)

  if [ "$http" != "204" ]; then
    echo "[kc-init] ${target_client}: login theme PUT FAILED: HTTP ${http}"
    cat /tmp/kc-theme-resp.json || true
    return 1
  fi

  # Verify rather than trust — see the note at the top of section 1. A 204 on a
  # client update does not guarantee the attribute survived.
  applied=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.attributes.login_theme // empty')

  if [ "$applied" != "$theme_name" ]; then
    echo "[kc-init] ${target_client}: login theme did NOT persist (got '${applied:-<unset>}', wanted '${theme_name}')"
    return 1
  fi

  echo "[kc-init] ${target_client}: login theme set to '${theme_name}'"
}

ensure_login_theme signals-ui signals

echo "[kc-init] per-client login themes ready."

# ────────────────────────────────────────────────────────────────────────────
# 7) Sign-out settings on aggregator-portal and signals-ui
#
# Both apps share one Keycloak sign-in, so signing out of one must end the
# other's session too. Keycloak does that by POSTing a logout token to each
# client's back-channel logout URL (aggregator-dpg#1046, signals-dpg#912).
# Keycloak calls the URL from inside the cluster, so it is the in-cluster
# service address, not the public host. An empty URL leaves the client alone.
#
# signals-ui's post-logout list must also allow every Signals origin, or a
# sign-out from the Signals app ends on Keycloak's "invalid redirect" page.
# render-realm.sh sets this on a fresh import; existing realms only get it
# here. Entries are ADDED, never removed, so a hand-added address survives.
#
# Same reason as the login theme above: realm JSON is read on first import only.
# ────────────────────────────────────────────────────────────────────────────

ensure_logout_settings() {
  target_client="$1"
  backchannel_url="$2"
  extra_post_logout="$3"   # "##"-separated entries to add; may be empty

  client_uuid=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients?clientId=${target_client}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.[0].id // empty')

  if [ -z "$client_uuid" ]; then
    echo "[kc-init] client '${target_client}' not found — skipping sign-out settings"
    return 0
  fi

  curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" > /tmp/kc-client-logout.json

  # Merge into the existing attributes, never replace them (see the login theme
  # note above).
  jq --arg url "$backchannel_url" --arg add "$extra_post_logout" '
    def entries: if . == null or . == "" then [] else split("##") end;
    (if $url != "" then
       .attributes."backchannel.logout.url" = $url
       | .attributes."backchannel.logout.session.required" = "true"
     else . end)
    | (if $add != "" then
         .attributes."post.logout.redirect.uris" =
           ((.attributes."post.logout.redirect.uris" | entries) as $have
            | ($have + [($add | entries)[] | select(. as $e | $have | index($e) | not)])
            | join("##"))
       else . end)
  ' /tmp/kc-client-logout.json > /tmp/kc-client-logout-new.json

  if [ "$(jq -S . /tmp/kc-client-logout.json)" = "$(jq -S . /tmp/kc-client-logout-new.json)" ]; then
    echo "[kc-init] ${target_client}: sign-out settings already set — skip"
    return 0
  fi

  http=$(curl -s -o /tmp/kc-logout-resp.json -w "%{http_code}" -X PUT \
    "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    --data @/tmp/kc-client-logout-new.json)

  if [ "$http" != "204" ]; then
    echo "[kc-init] ${target_client}: sign-out settings PUT FAILED: HTTP ${http}"
    cat /tmp/kc-logout-resp.json || true
    return 1
  fi

  # Verify rather than trust, as for the login theme.
  applied=$(curl -fsS "${KC_URL}/admin/realms/${REALM}/clients/${client_uuid}" \
    -H "Authorization: Bearer ${TOKEN}" | jq -r '.attributes."backchannel.logout.url" // empty')

  if [ -n "$backchannel_url" ] && [ "$applied" != "$backchannel_url" ]; then
    echo "[kc-init] ${target_client}: back-channel logout URL did NOT persist (got '${applied:-<unset>}')"
    return 1
  fi

  echo "[kc-init] ${target_client}: sign-out settings applied"
}

# Every Signals origin as "<origin>##<origin>/*", matching render-realm.sh.
signals_post_logout=$(printf '%s' "${SIGNALS_ORIGINS:-}" | tr ',' '\n' \
  | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' | awk '{ printf "%s%s##%s/*", (NR > 1 ? "##" : ""), $0, $0 }')

ensure_logout_settings aggregator-portal "${PORTAL_BACKCHANNEL_LOGOUT_URL:-}" ""
ensure_logout_settings signals-ui "${SIGNALS_BACKCHANNEL_LOGOUT_URL:-}" "$signals_post_logout"

echo "[kc-init] sign-out settings ready."
