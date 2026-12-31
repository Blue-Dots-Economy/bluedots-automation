{{- /*
Helpers for the keycloak-platform umbrella. The keycloak subchart keeps its own
`keycloak.*` helpers; these are for the release-level Secret, init Job and NOTES.
*/ -}}

{{- define "keycloak-platform.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "keycloak-platform.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: common-services
app.kubernetes.io/name: keycloak
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- /*
Secret name. `global.existingSecret` bypasses the rendered Secret entirely —
the operator must pre-create it carrying every key listed in templates/secrets.yaml.
Also how `helm lint`/`helm template` skip the requireSecret guard.
*/ -}}
{{- define "keycloak-platform.secretName" -}}
{{- $existing := default "" .Values.global.existingSecret -}}
{{- if $existing -}}
{{- $existing -}}
{{- else -}}
{{- printf "%s-secrets" (include "keycloak-platform.fullname" .) -}}
{{- end -}}
{{- end -}}

{{- /*
The realm name. Single source for the whole platform: the subchart's KC config,
the init Job, the Kong login rate-limit path, and both DPGs' KEYCLOAK_REALM.
No literal default anywhere — a per-instance value must be supplied.
*/ -}}
{{- define "keycloak-platform.realm" -}}
{{- required "global.keycloakRealm is required — the realm name is per-instance and must not default to a literal" .Values.global.keycloakRealm -}}
{{- end -}}

{{- define "keycloak-platform.publicBaseUrl" -}}
{{ .Values.global.publicProtocol }}://{{ .Values.global.publicHost }}
{{- end -}}

{{- /*
In-cluster base URL for server-to-server callers (the init Job, and what the
DPGs use for JWKS/Admin REST when they should not egress via Kong).
Derived from the release + namespace so it follows a rename.
*/ -}}
{{- define "keycloak-platform.internalUrl" -}}
{{- $svc := printf "%s-keycloak" (include "keycloak-platform.fullname" .) -}}
{{- printf "http://%s.%s.svc.cluster.local:%v/auth" $svc .Release.Namespace (.Values.keycloak.service.port | default 8080) -}}
{{- end -}}

{{- /*
Fail the render on a missing or placeholder secret, so the platform can never
deploy identity on a well-known default. Mirrors aggregator.requireSecret.
*/ -}}
{{- define "keycloak-platform.requireSecret" -}}
{{- $v := .value | default "" -}}
{{- if or (eq $v "") (eq $v "change-me") (hasPrefix "change-me" $v) -}}
{{- fail (printf "%s must be set to a real value (got %q). Real deploys supply it from the instance's secrets.yaml (../generate_secrets.sh); static renders should pass --set global.existingSecret=<name> to skip the Secret block." (ternary (printf "%s (or secrets.%s)" .key .name) (printf "secrets.%s" .name) (not (empty .key))) $v) -}}
{{- else -}}
{{- $v -}}
{{- end -}}
{{- end -}}

{{- /*
Names of the two ConfigMaps the keycloak SUBCHART renders. The init Job mounts
both so it can reuse render-realm.sh verbatim rather than duplicating the
placeholder substitution. Kept in step with charts/keycloak/templates/_helpers.tpl
(keycloak.realmConfigMap / keycloak.renderScriptConfigMap) — an umbrella cannot
call a subchart's helpers.
*/ -}}
{{- define "keycloak-platform.realmConfigMap" -}}
{{- printf "%s-keycloak-realm" (include "keycloak-platform.fullname" .) -}}
{{- end -}}

{{- define "keycloak-platform.renderScriptConfigMap" -}}
{{- printf "%s-keycloak-render" (include "keycloak-platform.fullname" .) -}}
{{- end -}}

{{- /*
Same derivation as the subchart's keycloak.signalsOrigins. The init Job renders
the realm too, so it must produce a byte-identical result — if these two drift,
the reconciler would import signals-ui with different allow-lists than the pod.
*/ -}}
{{- define "keycloak-platform.signalsOrigins" -}}
{{- if .Values.keycloak.signalsOrigins -}}
{{- join "," .Values.keycloak.signalsOrigins -}}
{{- else -}}
{{- $proto := .Values.global.publicProtocol | default "https" -}}
{{- $out := list -}}
{{- range (.Values.global.publicHosts | default list) -}}
{{- if . -}}{{- $out = append $out (printf "%s://%s" $proto .) -}}{{- end -}}
{{- end -}}
{{- join "," (uniq $out) -}}
{{- end -}}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "keycloak-platform.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- if not (kindIs "map" $g) }}{{ fail "global.secrets must be a map of groups (global.secrets.<group>.<key>)" }}{{ end -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if not (kindIs "map" $grp) }}{{ fail (printf "global.secrets.%s must be a map of keys" (first (splitList "." $p))) }}{{ end }}
{{- $gv := get $grp (last (splitList "." $p)) }}{{ if and $gv (ne (toString $gv) "UPDATE_THIS_VALUE") }}{{ $_ := set $out $k $gv }}{{ end }}
{{- end -}}
{{- end -}}

{{/* secrets (list ctx out): .Values.secrets with global.secrets taking precedence. */}}
{{- define "keycloak-platform.secrets" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "keycloak-platform.globalSecrets" (list (index . 1) $ctx.Values.secrets $ctx.Values.global (dict "kcBootstrapAdminPassword" "keycloak.bootstrapAdminPassword" "keycloakPostgresPassword" "postgres.keycloakPassword" "keycloakAdminClientSecret" "keycloak.adminClientSecret" "oidcClientSecret" "keycloak.oidcClientSecret" "signalsApiSecret" "keycloak.signalsApiClientSecret" "signalstackClientSecret" "keycloak.signalstackClientSecret" "voiceDpgSignalsSecret" "keycloak.voiceDpgSignalsSecret" "campaignManagerSecret" "keycloak.campaignManagerClientSecret" "signalsSearchClientSecret" "keycloak.signalsSearchClientSecret" "exchangeAdapterClientSecret" "keycloak.exchangeAdapterClientSecret" "aggregatorNotifySecret" "keycloak.aggregatorNotifySecret" "smtpUser" "smtp.user" "smtpPassword" "smtp.password" "msg91AuthKey" "msg91.authKey" "smsHttpSecret" "notification.keycloakSecret")) -}}
{{- end -}}

{{- /*
global.secrets.voiceClients as JSON. The signals chart lists the same ids in
VOICE_CLIENT_IDS. voice-dpg is a different client, already in realm.json.
*/ -}}
{{- define "keycloak-platform.voiceClients" -}}
{{- $clients := ((.Values.global | default dict).secrets | default dict).voiceClients | default dict -}}
{{- if not (kindIs "map" $clients) }}{{ fail "global.secrets.voiceClients must be a map of client id to secret" }}{{ end -}}
{{- range $id, $secret := $clients }}
{{- if or (not (regexMatch "^voice-[a-z0-9]+(-[a-z0-9]+)*$" $id)) (eq $id "voice-dpg") }}{{ fail (printf "global.secrets.voiceClients: %q must be voice-<bot>, in lower-case letters, digits and hyphens, and not voice-dpg" $id) }}{{ end }}
{{- if or (empty $secret) (eq (toString $secret) "UPDATE_THIS_VALUE") }}{{ fail (printf "global.secrets.voiceClients.%s has no secret; run generate_secrets.sh" $id) }}{{ end }}
{{- end -}}
{{- $clients | toJson -}}
{{- end -}}
