{{- define "adapter.fullname" -}}{{ include "common.fullname" . }}{{- end }}
{{- define "adapter.labels" -}}{{ include "common.labels" . }}{{- end }}
{{- define "adapter.selectorLabels" -}}{{ include "common.selectorLabels" . }}{{- end }}

{{/* global.exchange from global-values.yaml; the exchange id is required. */}}
{{- define "adapter.exchange" -}}
{{- $ex := dig "exchange" dict (.Values.global | default dict) -}}
{{- if not $ex.exchangeId -}}
{{- fail (printf "%s: global.exchange.exchangeId is required -- set _exchange_id in global-values.yaml" .Chart.Name) -}}
{{- end -}}
{{- toYaml $ex -}}
{{- end }}

{{/*
The adapter's config file, in the shape of exchange-adapter
deploy/exchange/config/exchange-a.yaml. Keep the module list and the step
order exactly as there.
*/}}
{{- define "adapter.config" -}}
{{- $ex := include "adapter.exchange" . | fromYaml -}}
{{- $id := $ex.exchangeId -}}
{{- $crawler := $ex.crawler | default dict -}}
appName: "bluedots-exchange-adapter"
serviceName: "bluedots-exchange-adapter"
log:
  level: {{ .Values.logLevel }}
  destinations:
    - type: stdout
  contextKeys:
    - transaction_id
    - message_id
    - subscriber_id
    - module_id
http:
  port: {{ .Values.port }}
  timeout:
    read: 30
    write: 30
    idle: 30
pluginManager:
  root: /app/plugins
  becknConstants:
    disableRemoteRefresh: true
plugins:
  otelsetup:
    id: otelsetup
    config:
      serviceName: "bluedots-exchange-adapter"
      metricNamePrefix: "exchange"
  registry: &registry
    id: sunbirdRegistry
    config:
      url: {{ tpl .Values.registry.url . }}
      cacheTTL: {{ .Values.registry.cacheTTL }}
  keyManager: &keyManager
    id: keymanager
    config:
      vaultAddr: {{ .Values.vault.addr }}
      kvVersion: {{ .Values.vault.kvVersion }}
      vaultPath: {{ .Values.vault.path }}
  crawler:
    id: crawler
    config:
      participantId: {{ $id | quote }}
      federationEnabled: "true"
      signingKeyFrom: keyManager
      federationSink: signalsSearch
      signalsSearchUrl: {{ $ex.signalsSearchUrl }}
      signalsSearchApiKeyEnv: SIGNALS_SEARCH_API_KEY
      federationRefreshSeconds: {{ $crawler.refreshSeconds | default 900 | toString | quote }}
      federationPageSize: {{ $crawler.pageSize | default 100 | toString | quote }}
      {{- range $peer, $seconds := ($crawler.refreshPerExchange | default dict) }}
      {{ printf "federationRefresh.%s" $peer | quote }}: {{ $seconds | toString | quote }}
      {{- end }}
modules:
  - name: exchangeReceiver
    path: /exchange/v1/receiver/
    handler:
      type: std
      role: bpp
      subscriberId: {{ $id | quote }}
      plugins:
        registry: *registry
        keyManager: *keyManager
        cache: &cache
          id: cache
          config:
            addr: {{ .Values.cache.addr }}
        signValidator: &signValidator
          id: signvalidator
          config:
            clockSkewToleranceSeconds: {{ .Values.signValidator.clockSkewToleranceSeconds | toString | quote }}
        signer: &signer
          id: signer
        steps:
          - id: exchangeSync
            config:
              signalsSearchUrl: {{ $ex.signalsSearchUrl }}
              signalsSearchApiKeyEnv: SIGNALS_SEARCH_API_KEY
        middleware:
          - id: reqpreprocessor
            config:
              contextKeys: transaction_id,message_id
              role: bpp
      steps:
        - validateSign
        - checkCrossNetworkRequester
        - exchangeSync
        - signAck
  # Internal only: not on the front door.
  - name: exchangeCaller
    path: /exchange/v1/caller/
    handler:
      type: std
      role: bap
      subscriberId: {{ $id | quote }}
      plugins:
        registry: *registry
        keyManager: *keyManager
        cache: *cache
        signValidator: *signValidator
        signer: *signer
        router:
          id: router
          config:
            routingConfig: /app/config/routing/caller.yaml
        middleware:
          - id: reqpreprocessor
            config:
              contextKeys: transaction_id,message_id
              role: bap
      steps:
        - addRoute
        - sign
        - validateAckSign
  # Internal only: POST /crawl/sync {"exchangeId": "..."}.
  - name: crawl
    path: /crawl/
    handler:
      type: catalogCrawl
{{- end }}

{{- define "adapter.routing" -}}
routingRules:
{{- range .Values.caller.targets }}
  - version: {{ .version | default "2.0.0" | quote }}
    targetType: "url"
    target:
      url: {{ required "caller.targets[].url is required" .url | quote }}
    endpoints:
      {{- toYaml (.endpoints | default (list "discover")) | nindent 6 }}
{{- else }} []
{{- end }}
{{- end }}
