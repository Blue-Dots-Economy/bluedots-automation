{{- define "worker.fullname" -}}
{{- printf "%s-worker" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "worker.releaseFullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "worker.secretName" -}}
{{- $existing := default "" .Values.global.existingSecret -}}
{{- if $existing -}}
{{- $existing -}}
{{- else -}}
{{- printf "%s-secrets" (include "worker.releaseFullname" .) -}}
{{- end -}}
{{- end -}}

{{- define "worker.globalConfigMap" -}}
{{- printf "%s-global" (include "worker.releaseFullname" .) -}}
{{- end -}}

{{- define "worker.appConfigMap" -}}
{{- printf "%s-worker" (include "worker.releaseFullname" .) -}}
{{- end -}}

{{- define "worker.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- include "worker.fullname" . -}}
{{- else -}}
default
{{- end -}}
{{- end -}}

{{- define "worker.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: aggregator-dpg
app.kubernetes.io/name: aggregator-dpg
app.kubernetes.io/component: worker
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "worker.selectorLabels" -}}
app.kubernetes.io/name: aggregator-dpg
app.kubernetes.io/component: worker
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "worker.image" -}}
{{- $tag := default .Chart.AppVersion .Values.image.tag -}}
{{- if .Values.global.imageRegistry -}}
{{ .Values.global.imageRegistry }}/{{ .Values.image.repository }}:{{ $tag }}
{{- else -}}
{{ .Values.image.repository }}:{{ $tag }}
{{- end -}}
{{- end -}}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "worker.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "worker.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/* Pod securityContext from podSecurityContext. An empty seccompProfile is left out. */}}
{{- define "worker.podSecurityContext" -}}
{{- $ctx := .Values.podSecurityContext | default dict }}
{{- if not $ctx.seccompProfile }}
{{- $ctx = omit $ctx "seccompProfile" }}
{{- end }}
{{- toYaml $ctx }}
{{- end -}}
