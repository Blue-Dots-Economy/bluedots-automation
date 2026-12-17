{{- define "search-embeddings.name" -}}search-embeddings{{- end -}}
{{- define "search-embeddings.fullname" -}}{{ if hasSuffix "search" .Release.Name }}{{ .Release.Name }}{{ else }}{{ .Release.Name }}-search{{ end }}-embeddings{{- end -}}
{{- define "search-embeddings.labels" -}}
app.kubernetes.io/name: {{ include "search-embeddings.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
{{- define "search-embeddings.selectorLabels" -}}
app.kubernetes.io/name: {{ include "search-embeddings.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
{{- define "search-embeddings.serviceAccountName" -}}{{ include "search-embeddings.fullname" . }}{{- end -}}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "search-embeddings.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/* Pod securityContext from podSecurityContext. An empty seccompProfile is left out. */}}
{{- define "search-embeddings.podSecurityContext" -}}
{{- $ctx := .Values.podSecurityContext | default dict }}
{{- if not $ctx.seccompProfile }}
{{- $ctx = omit $ctx "seccompProfile" }}
{{- end }}
{{- toYaml $ctx }}
{{- end -}}
