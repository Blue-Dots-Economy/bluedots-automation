{{- define "frontdoor.values" -}}{{- toYaml (index .Values "exchange-frontdoor") -}}{{- end }}
{{- define "frontdoor.fullname" -}}{{ .Release.Name }}-frontdoor{{- end }}
{{- define "frontdoor.selectorLabels" -}}
app.kubernetes.io/name: frontdoor
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
{{- define "frontdoor.labels" -}}
{{ include "frontdoor.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{- define "frontdoor.exchangeId" -}}
{{- $ex := .Values.global.exchange | default dict -}}
{{- required "exchange: global.exchange.exchangeId is required -- set _exchange_id in global-values.yaml" $ex.exchangeId -}}
{{- end }}

{{/*
exchange-adapter deploy/exchange/edge/server.conf.template, rendered by Helm
instead of the nginx image's envsubst. Kong terminates TLS, so this listens on
plain 8080 (the unprivileged image's port). The location blocks and the final
404 are unchanged.
*/}}
{{- define "frontdoor.nginxConf" -}}
{{- $id := include "frontdoor.exchangeId" . -}}
{{- $adapter := printf "%s-adapter:%v" .Release.Name (index .Values "exchange-adapter" "port") -}}
server {
    listen 8080;
    server_name {{ $id }};

    # The published documents, served as files written by `handshake.py publish`.
    location = /.well-known/exchange {
        alias /srv/data/pub/.well-known/exchange;
        default_type application/json;
        add_header Cache-Control "no-cache";
    }
    location = /.well-known/jwks.json {
        alias /srv/data/pub/.well-known/jwks.json;
        default_type application/json;
        add_header Cache-Control "no-cache";
    }
    location = /.well-known/schema-packs.json {
        alias /srv/data/pub/.well-known/schema-packs.json;
        default_type application/json;
        add_header Cache-Control "no-cache";
    }

    # Item schemas, written by `handshake.py publish` from signals.
    location /schemas/ {
        alias /srv/data/pub/schemas/;
        types { application/yaml yaml; application/ld+json jsonld; }
        default_type application/octet-stream;
        add_header Cache-Control "no-cache";
    }

    # Mapping files. The ones the Operator saves in the console are written by
    # the adapter into the published volume, as mappings/<peer>/<file> (R2.10
    # M4), so they are served first; exchange-frontdoor.mappings are served
    # when the volume has none of that name.
    location /mappings/ {
        root /srv/data/pub;
        try_files $uri @placed_mappings;
        types { application/yaml yaml; application/json json; }
        default_type application/octet-stream;
        add_header Cache-Control "no-cache";
    }
    location @placed_mappings {
        rewrite ^/mappings/(.*)$ /$1 break;
        root /srv/mappings;
        types { application/yaml yaml; application/json json; }
        default_type application/octet-stream;
        add_header Cache-Control "no-cache";
    }

    # Where another exchange sends its signed discover: the adapter's receiver.
    location = /discover {
        proxy_pass http://{{ $adapter }}/exchange/v1/receiver/discover;
        include /etc/nginx/federation/headers.inc;
    }
{{- range list "confirm" "on_status" "update" "cancel" }}

    # A signed {{ . }} from another exchange (R2.1, R2.5): the adapter's receiver.
    # The answer comes back in the same call, so the read timeout is longer.
    location = /{{ . }} {
        limit_except POST { deny all; }
        client_max_body_size 1m;
        proxy_read_timeout 30s;
        proxy_pass http://{{ $adapter }}/exchange/v1/receiver/{{ . }};
        include /etc/nginx/federation/headers.inc;
    }
{{- end }}
{{- range list "request" "accepted" "withdrawn" }}

    # A signed handshake {{ . }} from another exchange (R2.10). The Operator
    # APIs are not here; they stay internal.
    location = /exchange/v1/handshake/{{ . }} {
        limit_except POST { deny all; }
        client_max_body_size 1m;
        proxy_pass http://{{ $adapter }}/exchange/v1/handshake/{{ . }};
        include /etc/nginx/federation/headers.inc;
    }
{{- end }}

    # Anything else is not part of the contract.
    location / { return 404; }
}
{{- end }}

{{/* Pod imagePullSecrets for the umbrella's own pods: the names of every
imagePullSecret {private, name} passed in (a list) that is private. */}}
{{- define "exchange.imagePullSecrets" -}}
{{- $names := list }}
{{- range . }}
{{- $ps := . | default dict }}
{{- if eq (toString $ps.private) "true" }}
{{- $names = append $names (required "imagePullSecret.name is required when imagePullSecret.private is true" $ps.name) }}
{{- end }}
{{- end }}
{{- with $names }}
imagePullSecrets:
{{- range . | uniq }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end }}
