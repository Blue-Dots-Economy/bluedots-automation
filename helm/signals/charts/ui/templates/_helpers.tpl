{{- define "dpg-ui.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "dpg-ui.fullname" -}}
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

{{- define "dpg-ui.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "dpg-ui.labels" -}}
helm.sh/chart: {{ include "dpg-ui.chart" . }}
{{ include "dpg-ui.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "dpg-ui.selectorLabels" -}}
app.kubernetes.io/name: {{ include "dpg-ui.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "dpg-ui.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "dpg-ui.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "dpg-ui.imagePullSecrets" -}}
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
{{- define "dpg-ui.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if hasKey $grp (last (splitList "." $p)) }}{{ $_ := set $out $k (get $grp (last (splitList "." $p))) }}{{ end }}
{{- end -}}
{{- end -}}
