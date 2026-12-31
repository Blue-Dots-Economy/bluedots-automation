#!/usr/bin/env bash
# Assert the properties this repo's deployment realm MUST hold.
#
# Self-contained on purpose: no network, no app-repo checkout, no pinned ref.
# The app repos' infra/keycloak/ trees are independent developer-local setups
# (see the plan's §3.1), so a "drift from upstream" diff would be wrong — it
# would fail on the deliberate hardening differences. What matters is not that
# this file matches something else, but that it satisfies the invariants below.
#
# Usage: scripts/assert-realm.sh [path-to-realm.json]
# Exit:  0 all assertions pass, 1 otherwise (prints every failure, not just the first)

set -uo pipefail

# Default resolves against the REPO, not the caller's CWD. deploy_services.sh invokes this
# as `bash "$REPO_ROOT/scripts/assert-realm.sh"` without cd-ing there, and it is
# documented to be run from deploy/<instance>/ — so a CWD-relative default made
# `deploy_services.sh lint` fail its last step with "realm file not found" in every
# environment, while the same command passed from the repo root. An explicit path
# argument still wins.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REALM_FILE="${1:-$REPO_ROOT/helm/keycloak/charts/keycloak/files/realm.json}"

command -v jq >/dev/null || { echo "error: jq is required" >&2; exit 1; }
[ -f "$REALM_FILE" ] || { echo "error: realm file not found: $REALM_FILE" >&2; exit 1; }

FAILED=0
pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILED=1; }

q() { jq -r "$1" "$REALM_FILE"; }

echo "Asserting realm: $REALM_FILE"

# ── A1. No dev-host entries anywhere ─────────────────────────────────────────
# The highest-value check: it is a security property (a production client's
# redirect / post-logout / CORS allow-lists) and it is completely invisible in a
# working deployment. Covers the ##-delimited post.logout.redirect.uris
# attribute as well as the JSON arrays, because that one is easy to miss.
local_hits=$(q '[paths(type=="string" and test("localhost|127\\.0\\.0\\.1")) | join(".")] | .[]' 2>/dev/null)
if [ -z "$local_hits" ]; then
  pass "no localhost/127.0.0.1 in any client URL, origin or logout allow-list"
else
  fail "dev host reachable in production realm at these paths:"
  printf '           %s\n' $local_hits
fi

# ── A2. Exactly the three service accounts, no test fixtures ─────────────────
# The realm this replaced shipped `testuser` and `alice` into real environments.
users=$(q '[.users[]?.username] | sort | join(",")')
if [ "$users" = "service-account-aggregator-api,service-account-aggregator-notify,service-account-signals-api" ]; then
  pass "users are exactly the three service accounts"
else
  fail "unexpected users (test fixtures?): $users"
fi

# ── A3. All three realm roles ────────────────────────────────────────────────
# org_owner is load-bearing: org approval calls assignRealmRole(sub,'org_owner')
# and the realm this replaced had NO realm roles at all.
for role in org_owner signals_participant signals_admin; do
  if [ "$(q --arg r "$role" '[.roles.realm[]?.name] | index($r) != null' 2>/dev/null)" = "true" ] \
     || jq -e --arg r "$role" '[.roles.realm[]?.name] | index($r) != null' "$REALM_FILE" >/dev/null; then
    pass "realm role present: $role"
  else
    fail "realm role MISSING: $role"
  fi
done

# ── A4. All eleven clients, both DPGs ──────────────────────────────────────────
for client in aggregator-portal aggregator-api aggregator-bff \
              signals-ui signals-api aggregator-dpg voice-dpg campaign-manager \
              signals-search-client exchange-adapter aggregator-notify; do
  if jq -e --arg c "$client" '[.clients[].clientId] | index($c) != null' "$REALM_FILE" >/dev/null; then
    pass "client present: $client"
  else
    fail "client MISSING: $client"
  fi
done

# ── A4b. notification-service resource server, its roles, the signals-api grant
# NS validates bearer tokens; it never logs in itself, so the client is
# bearer-only with no secret and no login flow. Its two client roles keep
# sending (notify:send) separate from template/policy admin (templates:admin).
# The signals-api service account holds notify:send; that grant is also what
# puts aud=notification-service in its tokens (audience resolve).
if jq -e '[.clients[] | select(.clientId=="notification-service")] | length == 1 and (.[0] | .bearerOnly == true and .standardFlowEnabled == false and .serviceAccountsEnabled == false and .directAccessGrantsEnabled == false and (has("secret") | not))' "$REALM_FILE" >/dev/null; then
  pass "notification-service client is bearer-only with no secret or login flow"
else
  fail "notification-service client missing or not bearer-only/secretless"
fi

ns_roles=$(q '[.roles.client["notification-service"][]?.name] | sort | join(",")')
if [ "$ns_roles" = "notify:send,templates:admin" ]; then
  pass "notification-service client roles are notify:send + templates:admin"
else
  fail "notification-service client roles are '${ns_roles:-none}', expected 'notify:send,templates:admin'"
fi

sa_ns=$(q '[.users[]? | select(.username=="service-account-signals-api") | .clientRoles["notification-service"] // [] | sort | join(",")] | first // ""')
if [ "$sa_ns" = "notify:send" ]; then
  pass "service-account-signals-api holds notification-service notify:send"
else
  fail "service-account-signals-api notification-service roles are '${sa_ns:-none}', expected 'notify:send'"
fi

# ── A4c. aggregator-notify can only send through notification-service ────────
# The aggregator's NS caller. Its token must carry nothing but notify:send: no
# mappers (so no signals-api audience or acting-org claim) and no realm-admin.
if jq -e '[.clients[] | select(.clientId=="aggregator-notify")] | length == 1 and (.[0] | .publicClient == false and .serviceAccountsEnabled == true and .standardFlowEnabled == false and .directAccessGrantsEnabled == false and ((.protocolMappers // []) | length == 0))' "$REALM_FILE" >/dev/null; then
  pass "aggregator-notify is a confidential service-account client with no protocol mappers"
else
  fail "aggregator-notify missing, not a confidential service-account-only client, or has protocol mappers"
fi

sa_notify=$(q '[.users[]? | select(.username=="service-account-aggregator-notify") | .clientRoles // {} | to_entries[] | "\(.key):\(.value | sort | join("+"))"] | sort | join(",")')
if [ "$sa_notify" = "notification-service:notify:send" ] \
   && jq -e '[.users[]? | select(.username=="service-account-aggregator-notify") | (.realmRoles // []) | length] == [0]' "$REALM_FILE" >/dev/null; then
  pass "service-account-aggregator-notify holds only notification-service notify:send"
else
  fail "service-account-aggregator-notify roles are '${sa_notify:-none}', expected only 'notification-service:notify:send' (no realm-management, no realm roles)"
fi

# ── A5. Per-client login theme override ──────────────────────────────────────
# This is what lets ONE shared realm serve two brands. Without it, signals users
# silently get the aggregator-branded login page — cosmetic but very visible.
theme=$(q '.clients[] | select(.clientId=="signals-ui") | .attributes."login_theme" // "unset"')
if [ "$theme" = "signals" ]; then
  pass "signals-ui carries login_theme=signals"
else
  fail "signals-ui login_theme is '$theme', expected 'signals'"
fi

# ── A6. Flow-binding overrides are on exactly the two clients that need one ──
# Too few = a binding fell off. Too many = one leaked onto another client's
# login path, e.g. signals'. Kept as an exact allow-list rather than a
# contains-check for that reason.
#   aggregator-portal -> aggregator-portal-browser (adds the entitlement gate)
#   campaign-manager  -> aggregator-otp-browser    (plain OTP, no portal gate)
gated=$(q '[.clients[] | select((.authenticationFlowBindingOverrides // {}) != {}) | .clientId] | sort | join(",")')
if [ "$gated" = "aggregator-portal,campaign-manager" ]; then
  pass "flow-binding overrides on aggregator-portal + campaign-manager only"
else
  fail "expected flow-binding overrides on aggregator-portal + campaign-manager, found: '${gated:-none}'"
fi

# ── A6b. campaign-manager must NOT inherit the portal entitlement gate ───────
# Campaign-manager coordinators hold no portal entitlement, so binding them to
# aggregator-portal-browser would lock them out. It must point at the plain OTP
# browser flow — which is also what makes Keycloak ask for an emailed code
# instead of a password these users do not have.
otp_id=$(q '[.authenticationFlows[] | select(.alias=="aggregator-otp-browser") | .id] | first // ""')
cm_bind=$(q '[.clients[] | select(.clientId=="campaign-manager") | .authenticationFlowBindingOverrides.browser] | first // ""')
if [ -n "$otp_id" ] && [ "$cm_bind" = "$otp_id" ]; then
  pass "campaign-manager bound to aggregator-otp-browser (not the portal gate)"
else
  fail "campaign-manager browser binding '$cm_bind' != aggregator-otp-browser id '$otp_id'"
fi

# ── A6c. campaign-manager keeps its service account ─────────────────────────
# The S3 export's reader (/v1/campaign/dump) is called with a client-credentials
# token from this client. Without the service account there is no such token.
cm_sa=$(q '[.clients[] | select(.clientId=="campaign-manager") | .serviceAccountsEnabled] | first // false')
if [ "$cm_sa" = "true" ]; then
  pass "campaign-manager has serviceAccountsEnabled"
else
  fail "campaign-manager serviceAccountsEnabled is '$cm_sa', expected true"
fi

# ── A7. Realm name stays templated ───────────────────────────────────────────
# render-realm.sh substitutes it from KEYCLOAK_REALM. A literal here would
# hardcode the realm name and break the per-instance naming rule.
realm_name=$(q '.realm')
if [ "$realm_name" = "__KEYCLOAK_REALM__" ]; then
  pass "realm name is templated (__KEYCLOAK_REALM__)"
else
  fail "realm name is hardcoded to '$realm_name'"
fi

region=$(q '.attributes.phoneDefaultRegion')
if [ "$region" = "__PHONE_DEFAULT_REGION__" ]; then
  pass "phoneDefaultRegion is templated (__PHONE_DEFAULT_REGION__)"
else
  fail "phoneDefaultRegion is hardcoded to '$region'; it comes from PHONE_COUNTRIES"
fi

# ── A8. HTTPS required for external callers ──────────────────────────────────
# `external` not `all`: private (in-cluster) source addresses stay exempt so the
# keycloak-init Job can talk plain HTTP over the service URL.
ssl=$(q '.sslRequired')
if [ "$ssl" = "external" ]; then
  pass "sslRequired=external"
else
  fail "sslRequired is '$ssl', expected 'external'"
fi

# ── A9. Every placeholder is one render-realm.sh knows how to substitute ─────
# A stray placeholder is a deploy-time hard failure (render-realm.sh fails on
# unset vars). Catching it here turns that into a CI failure instead.
KNOWN='__KEYCLOAK_REALM__ __PUBLIC_BASE_URL__ __BRAND_LONG_NAME__ __PHONE_DEFAULT_REGION__
__AGGREGATOR_API_SECRET__ __AGGREGATOR_PORTAL_SECRET__ __AGGREGATOR_BFF_SECRET__
__SIGNALS_API_SECRET__ __SIGNALSTACK_CLIENT_SECRET__ __VOICE_DPG_SIGNALS_SECRET__ __CAMPAIGN_MANAGER_SECRET__
__CAMPAIGN_MANAGER_REDIRECT_URIS__ __SIGNALS_SEARCH_CLIENT_SECRET__ __EXCHANGE_ADAPTER_CLIENT_SECRET__ __AGGREGATOR_NOTIFY_SECRET__
__SMTP_HOST__ __SMTP_PORT__ __SMTP_FROM__ __SMTP_FROM_DISPLAY__ __SMTP_AUTH__
__SMTP_SSL__ __SMTP_STARTTLS__ __SMTP_USER__ __SMTP_PASSWORD__'
unknown=""
for ph in $(grep -o '__[A-Z0-9_]*__' "$REALM_FILE" | sort -u); do
  case " $(echo $KNOWN) " in *" $ph "*) ;; *) unknown="$unknown $ph" ;; esac
done
if [ -z "$unknown" ]; then
  pass "all placeholders are known to render-realm.sh"
else
  fail "unknown placeholder(s), render will fail at deploy:$unknown"
fi

# ── A10. Service-written identity attributes are admin-only ──────────────────
# They feed the portal gate and token claims the apps act on, and only service
# accounts write them through the admin API. build-realm.sh forces these
# declarations (H4); this catches a realm.json edited or built without it.
for attr in user_id decision_made aggregator_type org_id signalstack_org_id; do
  if jq -e --arg a "$attr" '
       .attributes."kc.user.profile.config" // "{}" | fromjson
       | [.attributes[]? | select(.name == $a)]
       | length == 1 and (.[0].permissions.edit == ["admin"]) and (.[0].permissions.view == ["admin"])
     ' "$REALM_FILE" >/dev/null 2>&1; then
    pass "user profile declares $attr admin-only"
  else
    fail "user profile does not declare $attr admin-only (view/edit [\"admin\"])"
  fi
done

# aggregator_id is the former name of user_id. A fresh realm has no stored
# values, so it is not declared; apply-user-profile.sh keeps it declared on an
# existing realm only while users still store it.
if jq -e '
     .attributes."kc.user.profile.config" // "{}" | fromjson
     | [.attributes[]? | select(.name == "aggregator_id")] | length == 0
   ' "$REALM_FILE" >/dev/null 2>&1; then
  pass "user profile does not declare aggregator_id"
else
  fail "user profile declares aggregator_id; user_id replaces it"
fi

# ── A11. aggregator_type is multivalued for the portal ───────────────────────
# A coordinator can serve several profile types. The aggregator reads them from
# the aggregator_type claim as a JSON array, so both the user-profile attribute
# and the aggregator-portal mapper must be multivalued (H4, H5). Single-valued,
# every coordinator is limited to one of their types.
if jq -e '
     .attributes."kc.user.profile.config" // "{}" | fromjson
     | [.attributes[]? | select(.name == "aggregator_type" and .multivalued == true)] | length == 1
   ' "$REALM_FILE" >/dev/null 2>&1; then
  pass "user profile declares aggregator_type multivalued"
else
  fail "user profile does not declare aggregator_type multivalued"
fi
if jq -e '
     [.clients[] | select(.clientId == "aggregator-portal") | .protocolMappers[]?
      | select(.name == "aggregator_type" and .config.multivalued == "true")] | length == 1
   ' "$REALM_FILE" >/dev/null 2>&1; then
  pass "aggregator-portal maps aggregator_type multivalued"
else
  fail "aggregator-portal aggregator_type mapper is missing or not multivalued"
fi

# ── A12. No client maps aggregator_id ────────────────────────────────────────
# user_id replaces aggregator_id; the apps read only user_id.
if jq -e '
     [.clients[] | .protocolMappers[]?
      | select(.config["claim.name"] == "aggregator_id" or .config["user.attribute"] == "aggregator_id")] | length == 0
   ' "$REALM_FILE" >/dev/null 2>&1; then
  pass "no client maps aggregator_id"
else
  fail "a client maps aggregator_id; user_id replaces it"
fi

# ── A13. The portal and campaign-manager map user_id ─────────────────────────
# user_id is the coordinator's users.id, the only id the apps read: a
# single-valued access-token claim from the user_id attribute.
for client in aggregator-portal campaign-manager; do
  if jq -e --arg c "$client" '
       [.clients[] | select(.clientId == $c) | .protocolMappers[]?
        | select(.protocolMapper == "oidc-usermodel-attribute-mapper"
                 and .config["user.attribute"] == "user_id"
                 and .config["claim.name"] == "user_id"
                 and .config["access.token.claim"] == "true"
                 and .config.multivalued == "false")] | length == 1
     ' "$REALM_FILE" >/dev/null 2>&1; then
    pass "$client maps user_id"
  else
    fail "$client does not map user_id (single-valued, access token)"
  fi
done

# ── A14. The portal and campaign-manager map roles (RBAC edge) ───────────────
for client in aggregator-portal campaign-manager; do
  if jq -e --arg c "$client" '
       [.clients[] | select(.clientId == $c) | .protocolMappers[]?
        | select(.protocolMapper == "oidc-usermodel-attribute-mapper"
                 and .config["user.attribute"] == "roles"
                 and .config["claim.name"] == "roles"
                 and .config["access.token.claim"] == "true"
                 and .config.multivalued == "true")] | length == 1
     ' "$REALM_FILE" >/dev/null 2>&1; then
    pass "$client maps roles"
  else
    fail "$client does not map roles (multivalued, access token)"
  fi
done

# ── A15. The portal token is accepted on Signals' forwarded-token path ───────
# aggregator-dpg forwards the coordinator's portal token to Signals. Signals
# needs `signals-api` in `aud` and exactly one org in `signals_acting_orgs`
# (from org_id, the coordinator's organisations.id, single value). signals-ui
# maps the same claim.
if jq -e '
     [.clients[] | select(.clientId == "aggregator-portal") | .protocolMappers[]?
      | select(.protocolMapper == "oidc-audience-mapper"
               and .config["included.client.audience"] == "signals-api"
               and .config["access.token.claim"] == "true")] | length == 1
   ' "$REALM_FILE" >/dev/null 2>&1; then
  pass "aggregator-portal adds the signals-api audience"
else
  fail "aggregator-portal does not add the signals-api audience"
fi
for client in aggregator-portal signals-ui; do
  if jq -e --arg c "$client" '
       [.clients[] | select(.clientId == $c) | .protocolMappers[]?
        | select(.config["claim.name"] == "signals_acting_orgs"
                 and .config["user.attribute"] == "org_id"
                 and .config.multivalued == "false"
                 and .config["access.token.claim"] == "true")] | length == 1
     ' "$REALM_FILE" >/dev/null 2>&1; then
    pass "$client maps signals_acting_orgs from org_id (single value)"
  else
    fail "$client does not map signals_acting_orgs from org_id"
  fi
done

# ── A16. Offline sessions are bounded and refresh tokens are not rotated ─────
# A coordinator's offline token is stored with a bulk job and refreshed by
# the aggregator worker (aggregator-dpg#1278).
if jq -e '.offlineSessionMaxLifespanEnabled == true and .offlineSessionMaxLifespan > 0
          and .offlineSessionIdleTimeout > 0 and (.revokeRefreshToken // false) == false' \
     "$REALM_FILE" >/dev/null 2>&1; then
  pass "offline sessions are bounded; refresh tokens are not rotated"
else
  fail "offline session limits are not set (offlineSessionMaxLifespanEnabled, offlineSessionMaxLifespan, offlineSessionIdleTimeout, revokeRefreshToken=false)"
fi

echo
if [ "$FAILED" -eq 0 ]; then
  echo "realm assertions: ALL PASSED"
else
  echo "realm assertions: FAILURES ABOVE — see docs/superpowers/plans/2026-08-04-keycloak-common-service.md §5.2/§10"
fi
exit "$FAILED"
