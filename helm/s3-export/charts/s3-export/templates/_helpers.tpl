{{- define "s3-export.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "s3-export.fullname" -}}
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

{{- define "s3-export.selectorLabels" -}}
app.kubernetes.io/name: {{ include "s3-export.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "s3-export.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "s3-export.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "s3-export.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "s3-export.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "s3-export.slug" -}}
{{- . | replace "_" "-" | lower | trunc 40 | trimSuffix "-" }}
{{- end }}

{{- define "s3-export.dbSecretName" -}}
{{- .Values.existingSecret | default (printf "%s-db" (include "s3-export.fullname" .)) }}
{{- end }}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "s3-export.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when present, even empty or UPDATE_THIS_VALUE. */}}
{{- define "s3-export.globalSecrets" -}}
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

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "s3-export.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/*
Name of the Secret carrying AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY, or "" if
the exporter should use no static credentials at all (the AWS/IRSA case).

Resolved in ONE place because the name is needed by both secret.yaml (to render
it) and cronjob.yaml (to mount it); duplicating the precedence rule is how the
two drift and the job silently starts with no credentials.
*/}}
{{- define "s3-export.credentialsSecretName" -}}
{{- if .Values.s3.existingCredentialsSecret -}}
{{- .Values.s3.existingCredentialsSecret -}}
{{- else if and .Values.s3.credentials.accessKeyId .Values.s3.credentials.secretAccessKey -}}
{{- printf "%s-s3" (include "s3-export.fullname" .) -}}
{{- end -}}
{{- end -}}
