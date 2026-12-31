{{- define "rayaSync.fullname" -}}
{{- printf "%s-raya-sync" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rayaSync.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: campaign-manager
app.kubernetes.io/component: raya-sync
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "rayaSync.selectorLabels" -}}
app.kubernetes.io/name: campaign-manager-raya-sync
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "rayaSync.image" -}}
{{ .Values.image.repository }}:{{ required "raya-sync.image.tag is required when raya-sync.enabled" .Values.image.tag }}
{{- end -}}

{{- define "rayaSync.secretName" -}}
{{- printf "%s-secrets" (include "rayaSync.fullname" .) -}}
{{- end -}}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "rayaSync.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{- define "rayaSync.secretEnv" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ include "rayaSync.secretName" .ctx }}
      key: {{ .name }}
      {{- if .optional }}
      optional: true
      {{- end }}
{{- end -}}

{{/* Duplicated across the three subcharts — keep in step. */}}
{{- define "rayaSync.databaseUrl" -}}
{{- printf "postgresql://%s:%s@%s:%v/%s" (urlquery (required "global.database.user is required" .user) | replace "+" "%20") (urlquery (required "global.secrets.postgres.campaignManagerPassword (or global.database.password) is required" .password) | replace "+" "%20") (required "global.database.host is required" .host) .port (required "global.database.name is required" .name) -}}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when present, even empty or UPDATE_THIS_VALUE. */}}
{{- define "rayaSync.globalSecrets" -}}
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

{{/* secretValues (list ctx out): DB and Raya passwords, with global.secrets taking precedence. */}}
{{- define "rayaSync.secretValues" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "rayaSync.globalSecrets" (list (index . 1) (dict "DB_PASSWORD" $ctx.Values.global.database.password "RAYA_API_KEY" $ctx.Values.global.rayaApiKey) $ctx.Values.global (dict "DB_PASSWORD" "postgres.campaignManagerPassword" "RAYA_API_KEY" "raya.apiKey")) -}}
{{- end -}}
