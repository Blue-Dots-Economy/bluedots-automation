{{- define "search.name" -}}search{{- end -}}
{{- define "search.fullname" -}}{{ if hasSuffix "search" .Release.Name }}{{ .Release.Name }}{{ else }}{{ .Release.Name }}-search{{ end }}{{- end -}}
{{- define "search.labels" -}}
app.kubernetes.io/name: {{ include "search.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
{{- define "search.selectorLabels" -}}
app.kubernetes.io/name: {{ include "search.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
{{- define "search.serviceAccountName" -}}{{ include "search.fullname" . }}{{- end -}}
{{- define "search.secretName" -}}{{ .Values.secrets.existingSecret | default (printf "%s-secrets" (include "search.fullname" .)) }}{{- end -}}
{{/* Reuse the api subchart's network-schema ConfigMap (single source of network
configs; no duplication). Defaults to the api fullname pattern; override via
.Values.networkSchemasConfigMap if the api is named differently. */}}
{{- define "search.schemasConfigMapName" -}}{{ .Values.networkSchemasConfigMap | default (printf "%s-schemas" (include "search.fullname" .)) }}{{- end -}}

{{/* Pull secret for this image, only when imagePullSecret.private is true; old list keys fail the render. */}}
{{- define "search.imagePullSecrets" -}}
{{- if or .Values.imagePullSecrets (.Values.global | default dict).imagePullSecrets }}
{{- fail "imagePullSecrets lists are no longer read: set <image>.imagePullSecret.private: true in global-images.yaml and use the current deploy_services.sh" }}
{{- end }}
{{- $ps := .Values.imagePullSecret | default dict }}
{{- if eq (toString $ps.private) "true" }}
imagePullSecrets:
  - name: {{ required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name }}
{{- end }}
{{- end -}}

{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "search.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- if not (kindIs "map" $g) }}{{ fail "global.secrets must be a map of groups (global.secrets.<group>.<key>)" }}{{ end -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if not (kindIs "map" $grp) }}{{ fail (printf "global.secrets.%s must be a map of keys" (first (splitList "." $p))) }}{{ end }}
{{- $gv := get $grp (last (splitList "." $p)) }}{{ if and $gv (ne (toString $gv) "UPDATE_THIS_VALUE") }}{{ $_ := set $out $k $gv }}{{ end }}
{{- end -}}
{{- end -}}

{{/* secretData (list ctx out): secrets.data with global.secrets taking precedence. */}}
{{- define "search.secretData" -}}
{{- $ctx := index . 0 -}}
{{- $_ := include "search.globalSecrets" (list (index . 1) $ctx.Values.secrets.data $ctx.Values.global (dict "POSTGRES_PASSWORD" "postgres.signalsPassword" "REDIS_PASSWORD" "redis.password" "KEYCLOAK_CLIENT_SECRET" "keycloak.signalsSearchClientSecret")) -}}
{{- end -}}

{{/* postgresHost: global.cloud.postgres.host when set, else postgres.host. */}}
{{- define "search.postgresHost" -}}
{{- include "search.cloudCheck" . -}}
{{- (((.Values.global | default dict).cloud | default dict).postgres | default dict).host | default .Values.postgres.host -}}
{{- end -}}

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "search.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/* Pod securityContext from podSecurityContext. An empty seccompProfile is left out. */}}
{{- define "search.podSecurityContext" -}}
{{- $ctx := .Values.podSecurityContext | default dict }}
{{- if not $ctx.seccompProfile }}
{{- $ctx = omit $ctx "seccompProfile" }}
{{- end }}
{{- toYaml $ctx }}
{{- end -}}
