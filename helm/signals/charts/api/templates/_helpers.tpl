{{/*
Expand the name of the chart.
*/}}
{{- define "dpg-api.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified app name.
*/}}
{{- define "dpg-api.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Chart label.
*/}}
{{- define "dpg-api.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "dpg-api.labels" -}}
helm.sh/chart: {{ include "dpg-api.chart" . }}
{{ include "dpg-api.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "dpg-api.selectorLabels" -}}
app.kubernetes.io/name: {{ include "dpg-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "dpg-api.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "dpg-api.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Secret name to mount as envFrom.
*/}}
{{- define "dpg-api.secretName" -}}
{{- if and (not .Values.secrets.create) .Values.secrets.existingSecret }}
{{- .Values.secrets.existingSecret }}
{{- else }}
{{- include "dpg-api.fullname" . }}
{{- end }}
{{- end }}

{{/*
envFrom sources for the migrate Job. The Job runs as a pre-install/pre-upgrade
hook, so it must NOT reference the api's own ConfigMap/Secret — those are
ordinary release resources that Helm creates only after pre-install hooks have
finished, so the Job would fail with CreateContainerConfigError. Point it at the
hook-scoped copies from migrate-env.yaml instead. An operator-supplied
existingSecret already exists outside the release, so that one is consumed
directly.
*/}}
{{- define "dpg-api.migrateEnvFrom" -}}
- configMapRef:
    name: {{ include "dpg-api.fullname" . }}-migrate-env
{{- if .Values.secrets.create }}
- secretRef:
    name: {{ include "dpg-api.fullname" . }}-migrate-env
{{- else }}
- secretRef:
    name: {{ include "dpg-api.secretName" . }}
{{- end }}
{{- end }}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "dpg-api.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/*
Country whose boundary the api checks caller-supplied coordinates against
(signals-dpg#789): config.GEOCODING_COUNTRY, upper-cased, when
geoBoundary.enabled. Empty → no boundary ConfigMap, no mount, no
GEOCODING_BOUNDARY_PATH; the api then skips the check (the geocoder country
restriction from GEOCODING_COUNTRY still applies). One helper so the ConfigMap,
the mount and the env var cannot disagree.
*/}}
{{- define "dpg-api.geoBoundaryCountry" -}}
{{- if .Values.geoBoundary.enabled -}}
{{- .Values.config.GEOCODING_COUNTRY | default "" | toString | trim | upper -}}
{{- end -}}
{{- end }}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when present, even empty or UPDATE_THIS_VALUE. */}}
{{- define "dpg-api.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- if not (kindIs "map" $g) }}{{ fail "global.secrets must be a map of groups (global.secrets.<group>.<key>)" }}{{ end -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if not (kindIs "map" $grp) }}{{ fail (printf "global.secrets.%s must be a map of keys" (first (splitList "." $p))) }}{{ end }}
{{- $leaf := last (splitList "." $p) }}{{ if hasKey $grp $leaf }}{{ $_ := set $out $k (get $grp $leaf | default "") }}{{ end }}
{{- end -}}
{{- end -}}

{{/* secretData (list ctx out): secrets.data with global.secrets taking precedence. */}}
{{- define "dpg-api.secretData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "dpg-api.globalSecrets" (list (index . 1) $ctx.Values.secrets.data $ctx.Values.global (dict "AUTH_SECRET" "signals.authSecret" "SIGNALS_PII_KEY" "signals.piiKey" "VERIFICATION_HASH_KEY" "signals.verificationHashKey" "POSTGRES_PASSWORD" "postgres.signalsPassword" "REDIS_PASSWORD" "redis.password" "AGGREGATOR_DPG_API_KEY" "apiKeys.signalstackAdmin" "NOTIFICATION_SERVICE_SECRET" "notification.dpgApiClientSecret" "SIGNALS_SEARCH_API_KEY" "apiKeys.signalsSearch" "RAYA_VOICE_BOT_API_KEY" "apiKeys.rayaVoiceBot" "INSTANCE_SHARED_SECRET" "signals.instanceSharedSecret" "KEYCLOAK_API_CLIENT_SECRET" "keycloak.signalsApiClientSecret")) -}}
{{- end -}}

{{/* postgresHost: global.cloud.postgres.host when set, else postgres.host. */}}
{{- define "dpg-api.postgresHost" -}}
{{- include "dpg-api.cloudCheck" . -}}
{{- (((.Values.global | default dict).cloud | default dict).postgres | default dict).host | default .Values.postgres.host -}}
{{- end -}}

{{/* configData (list ctx out): config with the signals values from global.cloud.signals taking precedence. */}}
{{- define "dpg-api.configData" -}}
{{- $ctx := index . 0 -}}{{- $out := index . 1 -}}
{{- range $k, $v := ($ctx.Values.config | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- include "dpg-api.cloudCheck" $ctx -}}
{{- $s := ((($ctx.Values.global | default dict).cloud | default dict).signals | default dict) -}}
{{- range $k := list "publicHost" "network" }}{{ if and (hasKey $s $k) (empty (get $s $k)) }}{{ fail (printf "global.cloud.signals.%s is empty; set it in cloud-values.yaml (written by ../provision_infra.sh aws, or filled by hand)" $k) }}{{ end }}{{ end -}}
{{- with $s.publicHost }}{{ $_ := set $out "API_DOMAIN" (printf "https://%s" .) }}{{ $_ := set $out "FRONTEND_BASE_URL" (printf "https://%s" .) }}{{ end -}}
{{- if hasKey $s "hostBindings" }}{{ $_ := set $out "UI_HOST_BINDINGS" $s.hostBindings }}{{ end -}}
{{- if hasKey $s "allowedOrigins" }}{{ $_ := set $out "ALLOWED_ORIGINS" $s.allowedOrigins }}{{ end -}}
{{- with $s.network }}{{ $_ := set $out "NETWORK_CONFIG_LOCAL_FILE" (printf "/app/schemas/%s.json" .) }}{{ end -}}
{{- end -}}

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "dpg-api.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/*
Pod-level /etc/hosts entries, from `global.hostAliases`. Same shape and the same
global key the aggregator web/api subcharts already use.

WHY THIS EXISTS: a cluster whose firewall forbids hairpin NAT cannot reach its
own public hostnames from inside. Server-side calls to Keycloak (OIDC discovery,
JWKS, admin REST) then hang until they time out, while browser logins work fine
because the browser is outside. Mapping the public hostname to the in-cluster
ingress IP keeps the URL — and therefore the OIDC issuer, which tokens are
validated against — unchanged.

Renders nothing when the list is empty, so AWS is byte-identical.
*/}}
{{- define "dpg-api.hostAliases" -}}
{{- with (.Values.global).hostAliases }}
hostAliases:
{{- range . }}
  - ip: {{ .ip | quote }}
    hostnames:
{{- range .hostnames }}
      - {{ . | quote }}
{{- end }}
{{- end }}
{{- end }}
{{- end -}}
