# search

Helm chart for **signals-search**, the search service behind Signals. A worker reads item events from Redis and indexes them in Postgres; an API answers search requests, including text-address search. A small embeddings server turns text into vectors.

It is a release of its own (`search`) in the `bd-discover` namespace. It has two subchart aliases, so values go under these keys:

| Subchart | Purpose |
|---|---|
| `search` | The worker and the API (one image, two Deployments), the Kong ingress, the Secret, and the network schemas ConfigMap. |
| `search-embeddings` | The embeddings server (`BAAI/bge-m3`). Set `search-embeddings.enabled: false` to use an external endpoint instead. |

## Before you configure

- The `common-services` release (Postgres and Redis) and the Signals release are deployed. Search reads the Signals database and its `item_search` table, which Signals creates; the worker fails at start if the table is missing.
- Keycloak is deployed with the `signals-search-client` client, for address search.
- The embeddings pod asks for 1 CPU and 3Gi of memory; the node needs room for it.
- The network schema file for your network, copied in by `deploy_search` from the saved app configs.
- DNS for the Signals host, pointing at Kong. Search is served on it under `/signals-search`.

## How to configure

Defaults are in `charts/search/values.yaml` and `charts/search-embeddings/values.yaml`. Do not edit them. In your instance folder (`deploy/<name>-cluster/`) set:

- `search-overrides.yaml`: ingress and TLS.
- `global-values.yaml`: hosts, network and Keycloak realm (the `_anchor` block at the top).
- `secrets.yaml`: passwords and the Keycloak client secret.
- `global-images.yaml`: the `search` image tag. `global-resources.yaml`: replicas and resources.

Deploy from inside `deploy/`:

```bash
export INSTANCE_DIR=<name>-cluster
bash deploy_services.sh deploy_search
```

The files are layered in this order, later wins: `global-resources.yaml`, `global-images.yaml`, `global-values.yaml`, `search-overrides.yaml`, `cloud-values.yaml`, `secrets.yaml`.

## Values to fill in

### Shared (`global`, in `global-values.yaml` and `cloud-values.yaml`)

| Key | What it is | Default / example |
|---|---|---|
| `global.publicHosts` | Hosts the API ingress serves. Set via `_signals_public_hosts`. | `[]` |
| `global.publicHost` | Used when `publicHosts` is empty. | `dpg.example.com` |
| `global.network` | Network whose schema search indexes. Required unless `search.schemas.networks` is set. | `blue_dot` |
| `global.keycloakRealm` | Realm used to build the token URL for address search. | `bluedots` |
| `global.keycloak.internalBaseUrl` | In-cluster Keycloak address. | `http://keycloak-keycloak.common-services.svc.cluster.local:8080/auth` |
| `global.cloud.signals.publicHost` | Public host written into the schemas (`cloud-values.yaml`). | `""` |

### Ingress (`search.api.ingress`, in `search-overrides.yaml`)

| Key | What it is | Default / example |
|---|---|---|
| `enabled`, `className` | Expose the API through Kong. | `false`; template sets `true`, `kong` |
| `tlsSecret` | Certificate Secret in this namespace. | `""`; template sets `search-tls` |
| `clusterIssuer` | cert-manager issuer. Empty means no cert-manager; create the Secret yourself. | `""`; template sets `letsencrypt-prod` |
| `forceSSLRedirect`, `httpsRedirectStatusCode` | Redirect http to https. Code must be 426, 301, 302, 307 or 308. | `true`, `308` |
| `hsts.enabled` | HSTS header from Kong. | `true` |

### Rate limit (`search.apiRateLimit`)

| Key | What it is | Default |
|---|---|---|
| `enabled`, `defaultMinute` | Per-IP requests per minute on the search routes. Renders only with the Kong ingress on. | `true`, `600` |

### Embeddings (`search.embedding`, `search-embeddings`)

| Key | What it is | Default |
|---|---|---|
| `search.embedding.baseUrl` | External embeddings endpoint. Empty uses this release's own embeddings service. | `""` |
| `search.embedding.rerankBaseUrl` | External rerank endpoint. Empty uses the in-release one. | `""` |
| `search.embedding.model`, `.dim` | Model name and vector size. Keep them in step with the embeddings server. | `BAAI/bge-m3`, `"1024"` |
| `search.secrets.data.EMBEDDING_API_KEY` | Key for an external endpoint. | `""` |
| `search-embeddings.embeddings.modelId`, `.revision` | Model served by the pod. | `BAAI/bge-m3`, pinned revision |
| `search-embeddings.reranker.enabled` | Run a reranker next to it. | `false` |
| `search-embeddings.resources` | The pod's requests and limits. | 1 CPU / 3Gi requests, 2 CPU / 8Gi limits |

### Address search (`search.geocode`)

Turns a typed address into coordinates by calling the Signals geocode endpoint with a Keycloak token.

| Key | What it is | Default |
|---|---|---|
| `enabled` | All or nothing: on, the API gets the full set of geocode settings. Needs the `signals-search-client` client and its secret, or the render fails. | `true` |
| `signalsUrl` | Signals API root, no `/api` suffix. | `http://signals-api.signals.svc.cluster.local:2742` |
| `keycloakTokenUrl` | Full token endpoint. Empty builds it from `global.keycloak.internalBaseUrl` and `global.keycloakRealm`. | `""` |
| `clientId` | Keycloak client. | `signals-search-client` |
| `timeoutMs` | Request timeout. | `2000` |
| `search.searchRadius.postalCodeMeters`, `.localityMeters`, `.cityMeters`, `.districtMeters` | Search radius for each kind of address. | `10000`, `10000`, `25000`, `50000` |

If you set `search.secrets.create: false`, your own Secret must contain `KEYCLOAK_CLIENT_SECRET`, or the API pod stays in `CreateContainerConfigError`. Either add the key or set `geocode.enabled: false`.

### Postgres and Redis

| Key | What it is | Default |
|---|---|---|
| `search.postgres.host`, `.port` | Shared Postgres. `global.cloud.postgres.host` wins when set. | `common-services-postgresql.common-services.svc.cluster.local`, `5432` |
| `search.secrets.data.POSTGRES_USER`, `.POSTGRES_DB` | Signals database login. | `dpg`, `dpg` |
| `search.redis.host`, `.port` | Shared Redis. | `common-services-redis-master.common-services.svc.cluster.local`, `6379` |

### Schemas and network

| Key | What it is | Default |
|---|---|---|
| `search.schemas.networks` | Networks to index. Empty uses `[global.network]`. Each needs `files/networks/<network>.json`, which `deploy_search` copies from the Signals schemas; a missing file fails the render. | `[]` |
| `search.schemas.crossNetworkUrl` | Signals API address placed in the schemas. `global.cloud.signals.publicHost` overrides it. | `http://signals-api:2742` |
| `search.networkSchemasConfigMap` | Name of a ConfigMap you supply instead of the chart's own. | `""` |

### Kubernetes feature fields (`search`, `search-embeddings`)

Set in `search-overrides.yaml`. Each field is turned off with the value in the last column. Fields marked 1.34 or 1.35 render only on that Kubernetes version or later. Changing any of them rolls the pods once.

| Key | What it is | Default | Off |
|---|---|---|---|
| `search.api.shutdown.preStopSleepSeconds`, `search-embeddings.shutdown.preStopSleepSeconds` | Seconds the container keeps serving after the pod starts to stop, so Kong and the Service drop it first (1.34). | `10` | `0` |
| `search.worker.shutdown.preStopSleepSeconds` | The same for the worker, which has no Service. | `0` | `0` |
| `search.<api\|worker>.shutdown.terminationGracePeriodSeconds`, `search-embeddings.shutdown.terminationGracePeriodSeconds` | Pod grace period, rendered only with the sleep. Keep it larger than the sleep. | `40` | — |
| `search.resizePolicy`, `search-embeddings.resizePolicy` | In-place resize: CPU without a restart, memory with a container restart (1.35). `search.resizePolicy` covers the api and the worker. | cpu `NotRequired`, memory `RestartContainer` | `[]` |
| `search.podSecurityContext.seccompProfile`, `search-embeddings.podSecurityContext.seccompProfile` | Pod seccomp profile. | `{type: RuntimeDefault}` | `null` |

### Secrets (`secrets.yaml`, under `global.secrets`)

| Key | What it is |
|---|---|
| `postgres.signalsPassword` | Password for `POSTGRES_USER`; search shares the Signals database login. |
| `redis.password` | Redis password. |
| `keycloak.signalsSearchClientSecret` | The `signals-search-client` secret. Must equal the value in the Keycloak release. |
