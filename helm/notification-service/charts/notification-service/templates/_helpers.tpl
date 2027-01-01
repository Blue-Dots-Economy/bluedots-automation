{{/*
Expand the name of the chart.
*/}}
{{- define "dpg-notification-service.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified app name.
*/}}
{{- define "dpg-notification-service.fullname" -}}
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
{{- define "dpg-notification-service.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "dpg-notification-service.labels" -}}
helm.sh/chart: {{ include "dpg-notification-service.chart" . }}
{{ include "dpg-notification-service.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "dpg-notification-service.selectorLabels" -}}
app.kubernetes.io/name: {{ include "dpg-notification-service.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "dpg-notification-service.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "dpg-notification-service.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
envFrom Secret name.
*/}}
{{- define "dpg-notification-service.secretName" -}}
{{- if and (not .Values.secrets.create) .Values.secrets.existingSecret }}
{{- .Values.secrets.existingSecret }}
{{- else }}
{{- include "dpg-notification-service.fullname" . }}
{{- end }}
{{- end }}

{{/*
Internal-secrets-json Secret name (mounted file, not envFrom).
*/}}
{{- define "dpg-notification-service.internalSecretsName" -}}
{{- if and (not .Values.internalSecrets.create) .Values.internalSecrets.existingSecret }}
{{- .Values.internalSecrets.existingSecret }}
{{- else }}
{{- printf "%s-internal" (include "dpg-notification-service.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "dpg-notification-service.imagePullSecrets" -}}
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
Keycloak bearer-auth env (NS_KEYCLOAK_ISSUER, NS_KEYCLOAK_JWKS_URI), DERIVED from
the shared Keycloak coordinates rather than set as free values, so the issuer
NS checks is byte-identical to the one the keycloak release mints and signals
validates. Same resolution chain as helm/signals/charts/api/templates/configmap.yaml,
most specific first:
  realm       keycloak.realm -> global.keycloak.realm -> global.keycloakRealm
  public base keycloak.publicBaseUrl -> global.keycloak.publicBaseUrl
              -> <publicProtocol>://global.keycloak.host/auth
              -> <publicProtocol>://global.publicHost/auth
  internal    keycloak.internalBaseUrl -> global.keycloak.internalBaseUrl
The host/publicHost fallbacks matter: environments leave publicBaseUrl empty and
rely on them, exactly as signals does.

Optional, unlike signals: if the realm or the public base does not resolve,
NEITHER variable is emitted. NS then runs with bearer auth off and keeps serving
HMAC callers. The JWKS URI uses the in-cluster address; without one it is
omitted and NS derives it from the issuer. Emits YAML map lines (or nothing).
*/}}
{{- define "dpg-notification-service.keycloakEnv" -}}
{{- $kc := .Values.keycloak | default dict }}
{{- $g := .Values.global | default dict }}
{{- $gkc := $g.keycloak | default dict }}
{{- $realm := $kc.realm | default $gkc.realm | default $g.keycloakRealm }}
{{- $publicBase := $kc.publicBaseUrl | default $gkc.publicBaseUrl }}
{{- if and (not $publicBase) $gkc.host }}
{{- $publicBase = printf "%s://%s/auth" ($g.publicProtocol | default "https") $gkc.host }}
{{- end }}
{{- if and (not $publicBase) $g.publicHost }}
{{- $publicBase = printf "%s://%s/auth" ($g.publicProtocol | default "https") $g.publicHost }}
{{- end }}
{{- $internalBase := $kc.internalBaseUrl | default $gkc.internalBaseUrl }}
{{- if and $realm $publicBase }}
NS_KEYCLOAK_ISSUER: {{ printf "%s/realms/%s" (trimSuffix "/" $publicBase) $realm | quote }}
{{- if $internalBase }}
NS_KEYCLOAK_JWKS_URI: {{ printf "%s/realms/%s/protocol/openid-connect/certs" (trimSuffix "/" $internalBase) $realm | quote }}
{{- end }}
{{- end }}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when present, even empty or UPDATE_THIS_VALUE. */}}
{{- define "dpg-notification-service.globalSecrets" -}}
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
{{- define "dpg-notification-service.secretData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "dpg-notification-service.globalSecrets" (list (index . 1) $ctx.Values.secrets.data $ctx.Values.global (dict "REDIS_PASSWORD" "redis.password" "SMTP_USER" "smtp.user" "SMTP_PASS" "smtp.password" "MSG91_AUTH_KEY" "msg91.authKey" "DATABASE_PASSWORD" "postgres.notificationPassword" "PINNACLE_API_KEY" "pinnacle.apiKey" "MUZZTECH_API_KEY" "muzztech.apiKey" "NS_RECIPIENT_HASH_KEY" "notification.recipientHashKey")) -}}
{{- end -}}

{{/* configData (list ctx out): config with the SMS settings from global.secrets taking precedence. */}}
{{- define "dpg-notification-service.configData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "dpg-notification-service.globalSecrets" (list (index . 1) $ctx.Values.config $ctx.Values.global (dict "SMS_LOGIN_OTP_TEMPLATE_ID" "msg91.templateId" "PINNACLE_SENDER_ID" "pinnacle.senderId" "PINNACLE_DLT_ENTITY_ID" "pinnacle.dltEntityId" "PINNACLE_LOGIN_OTP_TEMPLATE_ID" "pinnacle.loginOtpTemplateId" "SMS_LOGIN_OTP_BODY" "pinnacle.loginOtpBody" "MUZZTECH_SENDER_NAME" "muzztech.senderName")) -}}
{{- $net := ((($ctx.Values.global | default dict).cloud | default dict).signals | default dict).network }}
{{- if $net }}{{ $_ := set (index . 1) "NS_NETWORK" $net }}{{ end -}}
{{- end -}}

{{/* catalogueFiles: the fetched catalogue files present under files/catalogue/, comma-separated, Signals' first. */}}
{{- define "dpg-notification-service.catalogueFiles" -}}
{{- $present := list }}
{{- range list "ns-catalogue.json" "ns-catalogue.aggregator.json" }}
{{- if $.Files.Get (printf "files/catalogue/%s" .) }}{{ $present = append $present . }}{{ end }}
{{- end }}
{{- join "," $present }}
{{- end -}}

{{/* postgresHost: global.cloud.postgres.host when set, else postgres.host. */}}
{{- define "dpg-notification-service.postgresHost" -}}
{{- (((.Values.global | default dict).cloud | default dict).postgres | default dict).host | default .Values.postgres.host -}}
{{- end -}}

{{/* internal-secrets.json: internalSecrets.json with the entries set in global.secrets.notification overridden. */}}
{{- define "dpg-notification-service.internalSecretsJson" -}}
{{- $sec := (.Values.global | default dict).secrets | default dict -}}
{{- if not (kindIs "map" $sec) }}{{ fail "global.secrets must be a map of groups (global.secrets.<group>.<key>)" }}{{ end -}}
{{- $n := get $sec "notification" | default dict -}}
{{- if not (kindIs "map" $n) }}{{ fail "global.secrets.notification must be a map of keys" }}{{ end -}}
{{- if or (hasKey $n "dpgApiClientSecret") (hasKey $n "keycloakSecret") (hasKey $n "adminSecret") -}}
{{- $j := fromJson (.Values.internalSecrets.json | default "{}") -}}
{{- if hasKey $j "Error" }}{{ fail (printf "notification-service internalSecrets.json is not a JSON object: %s" $j.Error) }}{{ end -}}
{{- range $client, $key := dict "dpg-api-client" "dpgApiClientSecret" "keycloak" "keycloakSecret" }}
{{- if hasKey $n $key }}{{ $_ := set $j $client (dict "secret" (get $n $key)) }}{{ end }}
{{- end -}}
{{- if hasKey $n "adminSecret" }}{{ $_ := set $j "ns-admin" (dict "secret" $n.adminSecret "scopes" (list "templates:admin")) }}{{ end -}}
{{ toPrettyJson $j }}
{{ else -}}
{{ .Values.internalSecrets.json }}
{{- end -}}
{{- end -}}
