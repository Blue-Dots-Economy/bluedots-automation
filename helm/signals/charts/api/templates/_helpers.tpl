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
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current install.sh" }}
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
