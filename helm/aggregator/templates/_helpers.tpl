{{/*
  ───────────────────────────────────────────────────────────────────────────
  aggregator-dpg umbrella helpers
  Centralises naming, labels, image refs, and cross-cutting references that
  subcharts also need (via `include` with $top context).
  ───────────────────────────────────────────────────────────────────────────
*/}}

{{/*
  Full release-scoped name (release name truncated to 63 chars).
*/}}
{{- define "aggregator.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  Service-qualified name: {release}-{component}.
*/}}
{{- define "aggregator.componentName" -}}
{{- $top := .top -}}
{{- $component := .component -}}
{{- printf "%s-%s" (include "aggregator.fullname" $top) $component | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  Common labels applied to every resource in the chart.
*/}}
{{- define "aggregator.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: aggregator-dpg
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{/*
  Per-component selector labels. Usage:
    {{- include "aggregator.selectorLabels" (dict "top" $ "component" "api") | nindent 4 }}
*/}}
{{- define "aggregator.selectorLabels" -}}
{{- $top := .top -}}
app.kubernetes.io/name: aggregator-dpg
app.kubernetes.io/component: {{ .component }}
app.kubernetes.io/instance: {{ $top.Release.Name }}
{{- end -}}

{{/*
  Name of the Secret carrying credentials. If existingSecret is set we
  reference it; otherwise we use the umbrella-rendered Secret.
*/}}
{{- define "aggregator.secretName" -}}
{{- $existing := default .Values.secrets.existingSecret .Values.global.existingSecret -}}
{{- if $existing -}}
{{- $existing -}}
{{- else -}}
{{- printf "%s-secrets" (include "aggregator.fullname" .) -}}
{{- end -}}
{{- end -}}

{{/*
  Browser-facing base URL (e.g. https://portal.example.com).
*/}}
{{- define "aggregator.publicBaseUrl" -}}
{{ .Values.global.publicProtocol }}://{{ .Values.global.publicHost }}
{{- end -}}

{{/*
  Keycloak's browser-facing base — no longer necessarily this app's own host.
  Falls back to global.publicHost (the legacy shared-host arrangement). MUST
  resolve to the same value as the keycloak chart's `keycloak.authHost`, or
  discovery hits one host while tokens are minted by another.
*/}}
{{- define "aggregator.authBaseUrl" -}}
{{- $kc := .Values.global.keycloak | default dict -}}
{{ .Values.global.publicProtocol }}://{{ $kc.host | default .Values.global.publicHost }}
{{- end -}}

{{/*
  OIDC issuer URL (must match the `iss` claim Keycloak actually mints).
*/}}
{{- define "aggregator.oidcIssuer" -}}
{{ include "aggregator.authBaseUrl" . }}/auth/realms/{{ .Values.global.keycloakRealm }}
{{- end -}}

{{/*
  Public Keycloak base (e.g. https://auth.example.com/auth).
*/}}
{{- define "aggregator.keycloakUrl" -}}
{{ include "aggregator.authBaseUrl" . }}/auth
{{- end -}}

{{/*
  Internal in-cluster Keycloak Service DNS.

  Keycloak is no longer part of this release — it is the shared `keycloak`
  release in the common-services namespace (helm/keycloak), so this resolves
  cross-namespace. `global.keycloak.internalUrl` is a full-URL override for an
  environment still running a local Keycloak during migration.

  NOTE the PUBLIC issuer (aggregator.oidcIssuer / aggregator.keycloakUrl) is
  UNCHANGED by the move: Kong still serves /auth on the same public host. That is
  what makes this a low-risk cutover — tokens, redirect URIs and the
  aggregator-portal client config are all keyed on the public URL, not this one.
*/}}
{{- define "aggregator.keycloakInternalUrl" -}}
{{- if .Values.global.keycloak.internalUrl -}}
{{- .Values.global.keycloak.internalUrl -}}
{{- else -}}
{{- printf "http://%s.%s.svc.cluster.local:%v/auth" .Values.global.keycloak.serviceName .Values.global.keycloak.namespace (.Values.global.keycloak.servicePort | toString) -}}
{{- end -}}
{{- end -}}

{{/*
  SMTP host. Must be set by the operator (mail.smtp.host) — no in-cluster
  mailcatcher ships with the chart. Empty value surfaces as an empty env
  var so callers can fail fast.
*/}}
{{- define "aggregator.smtpHost" -}}
{{- .Values.mail.smtp.host -}}
{{- end -}}

{{/*
  Postgres host. Prefers global.cloud.postgres.host, then global.dataPlatform.postgresHost (full endpoint, e.g. an
  RDS hostname) when set; otherwise falls back to the in-cluster cross-namespace
  FQDN built from postgresService + namespace.
*/}}
{{- define "aggregator.postgresHost" -}}
{{- include "aggregator.cloudCheck" . -}}
{{- $cloud := (((.Values.global.cloud | default dict).postgres | default dict).host) -}}
{{- if or $cloud .Values.global.dataPlatform.postgresHost -}}
{{- $cloud | default .Values.global.dataPlatform.postgresHost -}}
{{- else -}}
{{- printf "%s.%s.svc.cluster.local" .Values.global.dataPlatform.postgresService .Values.global.dataPlatform.namespace -}}
{{- end -}}
{{- end -}}

{{/*
  Redis host — shared instance in the common-services release.
*/}}
{{- define "aggregator.redisHost" -}}
{{- printf "%s.%s.svc.cluster.local" .Values.global.dataPlatform.redisService .Values.global.dataPlatform.namespace -}}
{{- end -}}

{{/*
  Postgres connection URL used by api + worker.
*/}}
{{- define "aggregator.databaseUrl" -}}
postgres://{{ .Values.postgresql.auth.username }}:$(POSTGRES_PASSWORD)@{{ include "aggregator.postgresHost" . }}:5432/{{ .Values.postgresql.auth.database }}
{{- end -}}

{{/*
  Image reference helper.
  Usage:
    {{- include "aggregator.image" (dict "top" $ "image" .Values.aggregator-api.image) }}
*/}}
{{- define "aggregator.image" -}}
{{- $top := .top -}}
{{- $img := .image -}}
{{- $tag := default $top.Chart.AppVersion $img.tag -}}
{{- if $top.Values.global.imageRegistry -}}
{{ $top.Values.global.imageRegistry }}/{{ $img.repository }}:{{ $tag }}
{{- else -}}
{{ $img.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}

{{/*
  hostAliases block. Emit nothing when the list is empty so the Pod spec
  stays clean. Caller decides indentation:
    {{- include "aggregator.hostAliases" $ | nindent 6 }}
*/}}
{{- define "aggregator.hostAliases" -}}
{{- with .Values.global.hostAliases }}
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

{{/*
  Validate a mandatory secret: fail the render (loudly) when the value is empty
  or still a `change-me` placeholder, otherwise return it. This is what turns a
  forgotten credential into a deploy-time error instead of a cluster running on
  a well-known default. Only invoked when NOT using global.existingSecret.
  Usage:
    {{ include "aggregator.requireSecret" (dict "value" .Values.secrets.sessionKey "name" "sessionKey") | quote }}
*/}}
{{- define "aggregator.requireSecret" -}}
{{- $value := .value -}}
{{- $name := .name -}}
{{- if or (not $value) (hasPrefix "change-me" (toString $value)) -}}
{{- fail (printf "%s must be set to a real value (found empty or a 'change-me' placeholder). Provide it via the instance's secrets.yaml (../generate_secrets.sh), or set global.existingSecret to a pre-created Secret." (ternary (printf "%s (or secrets.%s)" .key $name) (printf "secrets.%s" $name) (not (empty .key)))) -}}
{{- end -}}
{{- $value -}}
{{- end -}}

{{/* signalstackAuthMode: how api + worker authenticate to Signals: bearer (Keycloak client-credentials token) | apikey (shared key); anything else fails the render. */}}
{{- define "aggregator.signalstackAuthMode" -}}
{{- $mode := toString ((.Values.global.signalstack | default dict).authMode | default "bearer") -}}
{{- if not (has $mode (list "bearer" "apikey")) }}{{ fail (printf "global.signalstack.authMode must be bearer or apikey, got %q" $mode) }}{{ end -}}
{{- $mode -}}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "aggregator.globalSecrets" -}}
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
{{- define "aggregator.secrets" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "aggregator.globalSecrets" (list (index . 1) $ctx.Values.secrets $ctx.Values.global (dict "postgresPassword" "postgres.aggregatorPassword" "redisPassword" "redis.password" "keycloakAdminClientSecret" "keycloak.adminClientSecret" "oidcClientSecret" "keycloak.oidcClientSecret" "approvalTokenSecret" "aggregator.approvalTokenSecret" "sessionKey" "aggregator.sessionKey" "smtpUser" "smtp.user" "smtpPassword" "smtp.password" "signalstackAdminKey" "apiKeys.signalstackAdmin" "signalstackClientSecret" "keycloak.signalstackClientSecret" "aggregatorNotifySecret" "keycloak.aggregatorNotifySecret" "rayaApiKey" "raya.apiKey" "awsAccessKeyId" "aws.accessKeyId" "awsSecretAccessKey" "aws.secretAccessKey")) -}}
{{- end -}}

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "aggregator.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/* A subchart's EMAIL_TRANSPORT: mailer | ns; anything else fails the render. */}}
{{- define "aggregator.emailTransport" -}}
{{- $transport := toString .Values.emailTransport -}}
{{- if not (has $transport (list "mailer" "ns")) -}}
{{- fail (printf "%s.emailTransport must be mailer or ns (got %q)" .Chart.Name $transport) -}}
{{- end -}}
{{- $transport -}}
{{- end -}}
