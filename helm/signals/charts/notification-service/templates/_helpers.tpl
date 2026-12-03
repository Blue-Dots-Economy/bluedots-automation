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
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current install.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "dpg-notification-service.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if hasKey $grp (last (splitList "." $p)) }}{{ $_ := set $out $k (get $grp (last (splitList "." $p))) }}{{ end }}
{{- end -}}
{{- end -}}

{{/* secretData (list ctx out): secrets.data with global.secrets taking precedence. */}}
{{- define "dpg-notification-service.secretData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "dpg-notification-service.globalSecrets" (list (index . 1) $ctx.Values.secrets.data $ctx.Values.global (dict "REDIS_PASSWORD" "redis.password" "SMTP_USER" "smtp.user" "SMTP_PASS" "smtp.password" "MSG91_AUTH_KEY" "msg91.authKey" "MSG91_TEMPLATE_ID" "msg91.templateId" "PINNACLE_API_KEY" "pinnacle.apiKey")) -}}
{{- end -}}

{{/* configData (list ctx out): config with the SMS settings from global.secrets taking precedence. */}}
{{- define "dpg-notification-service.configData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "dpg-notification-service.globalSecrets" (list (index . 1) $ctx.Values.config $ctx.Values.global (dict "SMS_LOGIN_OTP_TEMPLATE_ID" "msg91.templateId" "PINNACLE_SENDER_ID" "pinnacle.senderId" "PINNACLE_DLT_ENTITY_ID" "pinnacle.dltEntityId" "PINNACLE_LOGIN_OTP_TEMPLATE_ID" "pinnacle.loginOtpTemplateId" "SMS_LOGIN_OTP_BODY" "pinnacle.loginOtpBody")) -}}
{{- end -}}

{{/* internal-secrets.json: built from global.secrets.notification when set, else internalSecrets.json. */}}
{{- define "dpg-notification-service.internalSecretsJson" -}}
{{- $n := (((.Values.global | default dict).secrets | default dict).notification) | default dict -}}
{{- if hasKey $n "dpgApiClientSecret" -}}
{
  "dpg-api-client": {
    "secret": {{ $n.dpgApiClientSecret | toJson }}
  }{{ if hasKey $n "keycloakSecret" }},
  "keycloak": {
    "secret": {{ $n.keycloakSecret | toJson }}
  }{{ end }}
}
{{ else -}}
{{ .Values.internalSecrets.json }}
{{- end -}}
{{- end -}}
