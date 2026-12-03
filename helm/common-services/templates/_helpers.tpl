{{/*
Common labels for platform-managed resources.
*/}}
{{- define "platform.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "platform.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if hasKey $grp (last (splitList "." $p)) }}{{ $_ := set $out $k (get $grp (last (splitList "." $p))) }}{{ end }}
{{- end -}}
{{- end -}}

{{/* credentials (list ctx out): .Values.credentials with global.secrets taking precedence. */}}
{{- define "platform.credentials" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "platform.globalSecrets" (list (index . 1) $ctx.Values.credentials $ctx.Values.global (dict "postgresAdminPassword" "postgres.adminPassword" "aggregatorPassword" "postgres.aggregatorPassword" "dpgPassword" "postgres.signalsPassword" "aggregatorExportRoPassword" "postgres.aggregatorExportRoPassword" "campaignManagerSignalsRoPassword" "postgres.campaignManagerSignalsRoPassword" "keycloakPassword" "postgres.keycloakPassword" "redisPassword" "redis.password")) -}}
{{- end -}}
