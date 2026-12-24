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
{{- if not (kindIs "map" $g) }}{{ fail "global.secrets must be a map of groups (global.secrets.<group>.<key>)" }}{{ end -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if not (kindIs "map" $grp) }}{{ fail (printf "global.secrets.%s must be a map of keys" (first (splitList "." $p))) }}{{ end }}
{{- if hasKey $grp (last (splitList "." $p)) }}
{{- $val := get $grp (last (splitList "." $p)) -}}
{{- if has (toString ($val | default "")) (list "" "UPDATE_THIS_VALUE") }}{{ fail (printf "global.secrets.%s is empty; run generate_secrets.sh or remove the key" $p) }}{{ end }}
{{- $_ := set $out $k $val }}{{ end }}
{{- end -}}
{{- end -}}

{{/* credentials (list ctx out): .Values.credentials with global.secrets taking precedence. */}}
{{- define "platform.credentials" -}}
{{- $ctx := index . 0 -}}
{{- $map := dict "postgresAdminPassword" "postgres.adminPassword" "aggregatorPassword" "postgres.aggregatorPassword" "dpgPassword" "postgres.signalsPassword" "aggregatorExportRoPassword" "postgres.aggregatorExportRoPassword" "campaignManagerSignalsRoPassword" "postgres.campaignManagerSignalsRoPassword" "keycloakPassword" "postgres.keycloakPassword" "notificationPassword" "postgres.notificationPassword" "redisPassword" "redis.password" }}
{{- if (($ctx.Values.postgresBootstrap | default dict).registryRole | default dict).enabled }}{{ $_ := set $map "registryPassword" "postgres.registryPassword" }}{{ end }}{{/* only with the exchange on */}}
{{- $_ := include "platform.globalSecrets" (list (index . 1) $ctx.Values.credentials $ctx.Values.global $map) -}}
{{- end -}}

{{/* postgresHost: global.cloud.postgres.host when set, else postgres.host. */}}
{{- define "platform.postgresHost" -}}
{{- include "platform.cloudCheck" . -}}
{{- (((.Values.global | default dict).cloud | default dict).postgres | default dict).host | default .Values.postgres.host -}}
{{- end -}}

{{/* cloudCheck: fails with a clear message when global.cloud or one of its groups is not a map. */}}
{{- define "platform.cloudCheck" -}}
{{- $c := (.Values.global | default dict).cloud | default dict -}}
{{- if not (kindIs "map" $c) }}{{ fail "global.cloud must be a map of groups (global.cloud.<group>.<key>)" }}{{ end -}}
{{- range $k, $v := $c }}{{ if not (kindIs "map" $v) }}{{ fail (printf "global.cloud.%s must be a map of keys" $k) }}{{ end }}{{ end -}}
{{- end -}}

{{/*
Image pull secrets for this chart's OWN pod-producing templates (the vendored
subcharts each have their own equivalent).

WHY THIS EXISTS: these four templates previously emitted no imagePullSecrets at
all, so on a private registry their pods pulled anonymously and failed with
  pull access denied ... authorization failed: no basic auth credentials
The only workaround was patching the namespace's `default` ServiceAccount by
hand — invisible in the repo, and silently lost whenever the namespace is
recreated. This removes the need for that.

FORMAT: `global.imagePullSecrets` is a list of STRINGS here, matching this
chart's subcharts (minio, redis). Do not switch it to the {name: x} map form —
signals uses maps, these do not, and the two cannot share one value. See the
comment on `global:` in values.yaml.
*/}}
{{- define "platform.imagePullSecrets" -}}
{{- with (.Values.global).imagePullSecrets }}
imagePullSecrets:
{{- range . }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}
