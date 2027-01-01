{{- define "platformSync.fullname" -}}
{{- printf "%s-platform-sync" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "platformSync.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: campaign-manager
app.kubernetes.io/component: platform-sync
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "platformSync.selectorLabels" -}}
app.kubernetes.io/name: campaign-manager-platform-sync
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "platformSync.image" -}}
{{ .Values.image.repository }}:{{ required "platform-sync.image.tag is required when platform-sync.enabled" .Values.image.tag }}
{{- end -}}

{{- define "platformSync.secretName" -}}
{{- printf "%s-secrets" (include "platformSync.fullname" .) -}}
{{- end -}}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "platformSync.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{- define "platformSync.secretEnv" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ include "platformSync.secretName" .ctx }}
      key: {{ .name }}
      {{- if .optional }}
      optional: true
      {{- end }}
{{- end -}}

{{/* Duplicated across the three subcharts — keep in step. */}}
{{- define "platformSync.databaseUrl" -}}
{{- printf "postgresql://%s:%s@%s:%v/%s" (urlquery (required "global.database.user is required" .user) | replace "+" "%20") (urlquery (required "global.secrets.postgres.campaignManagerPassword (or global.database.password) is required" .password) | replace "+" "%20") (required "global.database.host is required" .host) .port (required "global.database.name is required" .name) -}}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when present, even empty or UPDATE_THIS_VALUE. */}}
{{- define "platformSync.globalSecrets" -}}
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

{{/* secretValues (list ctx out): secrets plus the DB password, with global.secrets taking precedence. */}}
{{- define "platformSync.secretValues" -}}
{{- $ctx := index . 0 -}}
{{- $src := merge (dict "DB_PASSWORD" $ctx.Values.global.database.password) ($ctx.Values.secrets | default dict) -}}
{{- $_ := include "platformSync.globalSecrets" (list (index . 1) $src $ctx.Values.global (dict "DB_PASSWORD" "postgres.campaignManagerPassword" "SIGNALS_DATABASE_URL" "postgres.campaignManagerSignalsRoUrl" "AGG_DATABASE_URL" "postgres.aggregatorExportRoUrl")) -}}
{{- $out := index . 1 -}}{{- $db := $ctx.Values.global.database | default dict -}}
{{- $pg := (($ctx.Values.global.secrets | default dict).postgres | default dict) -}}
{{- if and (not $out.SIGNALS_DATABASE_URL) $pg.campaignManagerSignalsRoPassword $db.host }}{{ $_ := set $out "SIGNALS_DATABASE_URL" (include "platformSync.databaseUrl" (dict "user" "campaign_manager_signals_ro" "password" $pg.campaignManagerSignalsRoPassword "host" $db.host "port" ($db.port | default 5432) "name" "dpg")) }}{{ end -}}
{{- if and (not $out.AGG_DATABASE_URL) $pg.aggregatorExportRoPassword $db.host }}{{ $_ := set $out "AGG_DATABASE_URL" (include "platformSync.databaseUrl" (dict "user" "aggregator_export_ro" "password" $pg.aggregatorExportRoPassword "host" $db.host "port" ($db.port | default 5432) "name" "aggregator")) }}{{ end -}}
{{- end -}}
