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
Keycloak as the adapter reaches it, from the same globals signals reads:
issuer (the public base: global.keycloak.publicBaseUrl, else
https://<global.keycloak.host>/auth, else https://<global.publicHost>/auth) and
the in-cluster base for tokens and keys (global.keycloak.internalBaseUrl).
*/}}
{{- define "adapter.keycloak" -}}
{{- $g := .Values.global | default dict -}}
{{- $gkc := $g.keycloak | default dict -}}
{{- $realm := $gkc.realm | default $g.keycloakRealm | required "exchange-adapter: global.keycloak.realm (or global.keycloakRealm) is required" -}}
{{- $public := $gkc.publicBaseUrl | default "" -}}
{{- if and (not $public) $gkc.host }}{{ $public = printf "%s://%s/auth" ($g.publicProtocol | default "https") $gkc.host }}{{ end -}}
{{- if and (not $public) $g.publicHost }}{{ $public = printf "%s://%s/auth" ($g.publicProtocol | default "https") $g.publicHost }}{{ end -}}
{{- $internal := $gkc.internalBaseUrl | required "exchange-adapter: global.keycloak.internalBaseUrl is required" -}}
{{- if not $public }}{{ fail "exchange-adapter: no Keycloak issuer resolved -- set global.keycloak.host (or global.publicHost, or global.keycloak.publicBaseUrl)" }}{{ end -}}
issuer: {{ printf "%s/realms/%s" (trimSuffix "/" $public) $realm | quote }}
jwksUrl: {{ printf "%s/realms/%s/protocol/openid-connect/certs" (trimSuffix "/" $internal) $realm | quote }}
tokenUrl: {{ printf "%s/realms/%s/protocol/openid-connect/token" (trimSuffix "/" $internal) $realm | quote }}
{{- end }}

{{/*
The adapter's config file: exchange-adapter deploy/exchange/config/exchange.yaml
(the template the local stacks fill in), with this release's values. Keep the
module list, the step order and the settings exactly as there.
*/}}
{{- define "adapter.config" -}}
{{- $ex := include "adapter.exchange" . | fromYaml -}}
{{- $kc := include "adapter.keycloak" . | fromYaml -}}
{{- $id := $ex.exchangeId -}}
{{- $crawler := $ex.crawler | default dict -}}
{{- $registry := printf "http://%s-registry:8081" .Release.Name -}}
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
  # Sync job (R1.4): copies each admitted source exchange's records into this
  # exchange's signals-search.
  crawler:
    id: crawler
    config:
      participantId: {{ $id | quote }}
      federationEnabled: "true"
      signingKeyFrom: keyManager
      federationSink: signalsSearch
      signalsSearchUrl: {{ $ex.signalsSearchUrl }}
      federationRefreshSeconds: {{ $crawler.refreshSeconds | default 900 | toString | quote }}
      federationPageSize: {{ $crawler.pageSize | default 100 | toString | quote }}
      {{- range $peer, $seconds := ($crawler.refreshPerExchange | default dict) }}
      {{ printf "federationRefresh.%s" $peer | quote }}: {{ $seconds | toString | quote }}
      {{- end }}
      # The adapter's token for signals-search and signals-dpg (R2.1-R2.3): a
      # Keycloak client-credentials grant for client exchange-adapter.
      <<: &serviceToken
        tokenUrl: {{ $kc.tokenUrl }}
        clientId: exchange-adapter
        clientSecretEnv: EXCHANGE_ADAPTER_CLIENT_SECRET
modules:
  # Accepts signed calls from other exchanges, through the front door.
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
              <<: *serviceToken
          # A confirm, an action another exchange's user takes on a record of
          # this one, performed on signals-dpg (R2.1).
          - id: exchangeAction
            config:
              signalsDpgUrl: {{ $ex.signalsApiUrl }}
              redisAddr: {{ .Values.cache.addr }}
              # This adapter's own address (R2.5).
              adapterUrl: {{ printf "http://127.0.0.1:%v" .Values.port }}
              <<: *serviceToken
        middleware:
          - id: reqpreprocessor
            config:
              contextKeys: transaction_id,message_id
              role: bpp
      steps:
        - validateSign
        - openAction
        - checkCrossNetworkRequester
        - exchangeSync
        - exchangeAction
        - sealAction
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
  # Action entry (R2.2, R2.5): the API host's ingress sends these paths here.
  - name: actionEntry
    path: /api/v1/action/perform
    handler:
      type: actionEntry
      subscriberId: {{ $id | quote }}
      plugins: &actionEntryPlugins
        registry: *registry
        keyManager: *keyManager
        cache: *cache
        signValidator: *signValidator
      settings: &actionEntrySettings
        signalsDpgUrl: {{ $ex.signalsApiUrl }}
        confirmTimeout: 10s
        redisAddr: {{ .Values.cache.addr }}
        <<: *serviceToken
  - name: actionEntryBulk
    path: /api/v1/action/perform/bulk
    handler:
      type: actionEntry
      subscriberId: {{ $id | quote }}
      plugins: *actionEntryPlugins
      settings: *actionEntrySettings
  - name: actionEntryStatus
    path: /api/v1/action/update-status
    handler:
      type: actionEntry
      subscriberId: {{ $id | quote }}
      plugins: *actionEntryPlugins
      settings: *actionEntrySettings
  # Internal, loopback only (R2.5).
  - name: actionEntryInternal
    path: /exchange/v1/internal/update
    handler:
      type: actionEntry
      subscriberId: {{ $id | quote }}
      plugins: *actionEntryPlugins
      settings: *actionEntrySettings
  # Internal only: POST /crawl/sync {"exchangeId": "..."}.
  - name: crawl
    path: /crawl/
    handler:
      type: catalogCrawl
  # Operator APIs (R2.10), for the aggregator console: a client-credentials
  # token from this realm, from a client in clientIds (default aggregator-dpg).
  # Internal only, not on the front door.
  - name: operatorApi
    path: /exchange/v1/operator/
    handler:
      type: operatorApi
      subscriberId: {{ $id | quote }}
      registryUrl: {{ $registry }}
      plugins: &handshakePlugins
        registry: *registry
        keyManager: *keyManager
        cache: *cache
      settings:
        issuer: {{ $kc.issuer }}
        jwksUrl: {{ $kc.jwksUrl }}
        signalsApiUrl: {{ $ex.signalsApiUrl }}
        signalsSearchUrl: {{ $ex.signalsSearchUrl }}
        tokenUrl: {{ $kc.tokenUrl }}
        tokenClientId: exchange-adapter
        clientSecretEnv: EXCHANGE_ADAPTER_CLIENT_SECRET
        # This exchange's published documents, on the volume the front door serves.
        publishDir: {{ .Values.publishDir }}
        descriptorPath: /.well-known/exchange
        name: {{ $ex.exchangeName | default $id | quote }}
        operatingProfile: {{ .Values.operatingProfile | quote }}
  # Handshake messages from other exchanges, through the front door.
  - name: handshake
    path: /exchange/v1/handshake/
    handler:
      type: handshake
      subscriberId: {{ $id | quote }}
      registryUrl: {{ $registry }}
      plugins: *handshakePlugins
      settings:
        signalsApiUrl: {{ $ex.signalsApiUrl }}
        signalsSearchUrl: {{ $ex.signalsSearchUrl }}
        tokenUrl: {{ $kc.tokenUrl }}
        tokenClientId: exchange-adapter
        clientSecretEnv: EXCHANGE_ADAPTER_CLIENT_SECRET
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
