{{/* globalSecrets (list out src global map): out = src, then each "key: group.name" in map taken from global.secrets.group.name when set. */}}
{{- define "monitoring.globalSecrets" -}}
{{- $out := index . 0 -}}
{{- range $k, $v := (index . 1 | default dict) }}{{ $_ := set $out $k $v }}{{ end -}}
{{- $g := (index . 2 | default dict).secrets | default dict -}}
{{- range $k, $p := index . 3 }}
{{- $grp := get $g (first (splitList "." $p)) | default dict }}
{{- if hasKey $grp (last (splitList "." $p)) }}{{ $_ := set $out $k (get $grp (last (splitList "." $p))) }}{{ end }}
{{- end -}}
{{- end -}}
