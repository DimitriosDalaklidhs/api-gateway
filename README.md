# API Gateway

A reverse-proxy API gateway built with FastAPI, httpx and Redis. It routes
requests by path, rate-limits per client IP, caches responses, checks JWTs and
trips a circuit breaker when a downstream fails. All shared state lives in
Redis, so any number of gateway replicas behave as one.

It runs on a self-managed single-node **k3s** cluster on a Hetzner VPS,
installed as a **Helm** chart. GitHub Actions tests every change, builds the
images, starts them the way the cluster runs them and publishes them to GHCR,
then installs the chart on a throwaway cluster and tests it there.
**Prometheus + Grafana** track traffic,
errors, latency and breaker state, with alert rules on top. Ingress and TLS
come next (in progress).

```mermaid
flowchart LR
    subgraph GH["GitHub Actions"]
        CI["CI: tests + image smoke test"] --> CD["CD: publish images"]
    end
    CD --> GHCR[("GHCR")]

    subgraph K3S["Hetzner VPS · single-node k3s"]
        subgraph APP["namespace: gateway"]
            SVC["Service: gateway"] --> GW1["gateway pod"]
            SVC --> GW2["gateway pod"]
            GW1 --> R[("Redis")]
            GW2 --> R
            GW1 --> M["mock-service"]
            GW2 --> M
        end
        subgraph MON["namespace: monitoring"]
            P["Prometheus"] --> G["Grafana"]
        end
    end

    GHCR -. image pull .-> GW1
    GHCR -. image pull .-> GW2
    P -. scrape /metrics .-> GW1
    P -. scrape /metrics .-> GW2
```

## Features

| Feature | How it works |
|---|---|
| Routing | Longest-prefix match on the path; optional prefix stripping; the path is forwarded exactly as the client sent it |
| Rate limiting | Fixed-window counter per client IP and route in Redis (atomic Lua), each route with its own limit or the configured default; temporary bans set and lifted through the admin API |
| Retries | Exponential backoff on timeouts and configurable 5xx codes, for idempotent methods only; any method is retried if the connection never opened |
| Circuit breaker | CLOSED → OPEN → HALF_OPEN per downstream, one outcome per client request, state shared through Redis |
| Response cache | Redis cache for successful GETs, keyed per caller (`Authorization` and `Cookie`); a response with `Set-Cookie` or `Cache-Control: private`, `no-store` or `no-cache` is not stored; TTL from config, invalidation by path pattern via the admin API |
| JWT auth | Bearer tokens, required per route; a token must carry an expiry |
| Observability | JSON logs with a request ID carried end to end; Prometheus metrics at `/metrics`; alert rules |
| Admin API | `/admin/*` to inspect and reset breakers, limits, bans and cache |
| Mock service | Fake downstream with failure injection, for demos and manual testing |

## Project structure

```
.
├── .github/workflows/
│   ├── main.yml               # CI: ruff + pytest, then both images built and run as the pods run them
│   ├── infra.yml              # Infra checks: the chart and manifests, Prometheus and Alertmanager configs, a throwaway cluster, Terraform
│   ├── scan.yml               # Image scan: Trivy, on changes and every week
│   └── cd.yml                 # CD: build both images, scan them, push to GHCR, optional deploy
├── .github/dependabot.yml     # Weekly pull request moving the pinned actions forward
│
├── charts/api-gateway/        # Helm chart: the gateway, Redis, the mock service and their network policies
│   ├── Chart.yaml
│   ├── values.yaml            # What differs between installs: images, replicas, resources, public entrance
│   ├── values.schema.json     # Rejects unknown or mistyped values at install time
│   └── templates/
│       ├── gateway.yaml       # Deployment (2 replicas, scrape annotations, config checksum) + Service
│       ├── redis.yaml         # PVC + Deployment + Service
│       ├── mock-service.yaml  # Deployment + Service
│       ├── configmap.yaml     # gateway/config.yaml, passed in with --set-file
│       ├── network-policy.yaml # Who may connect to what
│       ├── ingress.yaml       # Optional public entrance: Traefik, HTTPS, body limit
│       └── tests/smoke.yaml   # `helm test`: a pod that goes through the gateway to Redis and the mock
├── deploy/hetzner.yaml        # The Hetzner cluster's values (the public entrance goes on here)
├── k8s/
│   ├── cluster-setup.yaml     # Once per cluster, for the public entrance: certificate issuer, Traefik setting
│   └── monitoring/            # Prometheus + alert rules, Alertmanager, Grafana, dashboard, network policy
│
├── scripts/
│   ├── smoke-test.sh          # Runs the images under the pod constraints, in CI or locally
│   ├── cluster-test.sh        # Installs the chart on a throwaway k3s cluster and checks it, in CI or locally
│   ├── deploy.sh              # Puts one commit's chart, config and images on the cluster as a Helm revision, tests it, rolls back on failure
│   └── configmap_file.py      # Prints one file out of a ConfigMap manifest
│
├── terraform/                 # Earlier AWS target, kept as reference
│
└── gateway/
    ├── main.py                # FastAPI app, lifespan, middleware wiring
    ├── config.yaml            # Route table + all tunable settings
    ├── mock_service.py        # Fake downstream with failure injection
    ├── Dockerfile, Dockerfile.mock, docker-compose.yml
    ├── requirements.txt       # What the images install
    ├── requirements-dev.txt   # The above plus pytest; not installed into the images
    ├── core/                  # Settings loader, JSON logging, Redis client
    ├── services/              # proxy + retry, rate limiter, circuit breaker, cache, auth
    ├── routers/               # proxy catch-all, admin API, /metrics
    ├── utils/                 # Logging middleware (request ID, latency), error responses
    └── tests/test_gateway.py  # 74 unit + integration tests
```

## Quick start

### Docker Compose

```bash
cd gateway
docker compose up --build
```

Gateway on `localhost:8000`, mock service on `localhost:8010`, Redis on
`localhost:6379`. The last two are published on the loopback interface only.

### Local development

`config.yaml` uses the Compose and Kubernetes hostnames `redis` and
`mock-service`. Run those two in Compose and point the names at your machine,
so the same config works everywhere:

```bash
cd gateway
docker compose up -d redis mock-service
echo "127.0.0.1 redis mock-service" | sudo tee -a /etc/hosts   # once
pip install -r requirements.txt
uvicorn main:app --port 8000 --reload --no-proxy-headers
```

### Any Kubernetes cluster

The Helm chart in `charts/api-gateway` pulls the public images from GHCR, so it
installs on minikube, k3s or any other cluster without building anything
locally. It needs Helm 4. The one thing it does not contain is the Secret,
which is created on the cluster first:

```bash
kubectl create namespace gateway
kubectl create secret generic gateway-secret -n gateway \
  --from-literal=JWT_SECRET_KEY="$(openssl rand -hex 32)" \
  --from-literal=REDIS_PASSWORD="$(openssl rand -hex 24)"

# From the repository root
helm upgrade --install gateway charts/api-gateway --namespace gateway \
  --set-file config=gateway/config.yaml --wait
helm test gateway --namespace gateway --logs
kubectl -n gateway port-forward svc/gateway 8000:8000
```

`--set-file` hands the chart `gateway/config.yaml` itself, so the cluster runs
the same file as Compose and local development. What can differ between
installs (image tags, replicas, resources, the public entrance) is a value in
`values.yaml`, and `values.schema.json` makes Helm refuse a value it doesn't
know, so a typo fails the install instead of being ignored. The release is
always `gateway` in the namespace `gateway`: the object names are fixed,
because `config.yaml` reaches Redis and the mock by their Service names and the
monitoring stack finds the gateway by its namespace and `app` label.

## Deployment: Hetzner + k3s

| | |
|---|---|
| Server | Hetzner CX23: 2 vCPU, 4 GB RAM, Ubuntu 26.04 LTS |
| Hardening | Non-root user, key-only SSH, root login disabled, UFW allowing 22/80/443 plus the k3s pod and service ranges |
| Kubernetes | k3s, single node; bundles Traefik, CoreDNS and the local-path storage provisioner |
| Deploys | Helm 4.3.3, the version CI uses; one release, `gateway`, with its revision history |
| Images | Pulled straight from public GHCR; no registry credentials on the cluster |

### First deploy

Helm on the server, checked against the same checksum CI pins:

```bash
curl -fsSLO https://get.helm.sh/helm-v4.3.3-linux-amd64.tar.gz
echo "6cdf79e68da335e67f615c89c9ff090ff4733dbfef5ee8fd5f93ffbdd7460656  helm-v4.3.3-linux-amd64.tar.gz" | sha256sum -c -
tar -xzf helm-v4.3.3-linux-amd64.tar.gz linux-amd64/helm
sudo install linux-amd64/helm /usr/local/bin/helm
```

Then the namespace and the Secret from "Any Kubernetes cluster", and
`scripts/deploy.sh` with the commit to run (below). The Secret exists only on
the cluster: the chart refers to it but never creates or changes it, so the
keys stay what they were set to.

### Updating

A push to `main` runs CI, then CD publishes `:gateway-<sha>` and `:mock-<sha>`,
plus the moving `:gateway` and `:mock` tags that a first install starts from.
To put a commit on the cluster, on the server:

```bash
scripts/deploy.sh <sha>     # the first 7 characters of the commit
```

It reads that commit's files from a clone of this repository on the server
(`~/api-gateway`, or the path in `REPO`), after fetching `main` into it, and
refuses a commit that is not on `main`. One `helm upgrade --install` then puts
the commit's chart, its `config.yaml`, the cluster's values
(`deploy/hetzner.yaml`) and both images, pinned to the commit's tags, on the
cluster as a new revision of the release. Helm waits for the new pods to pass
their readiness probes and puts the previous revision back if they don't. When
they do, `helm test` sends requests through the gateway to Redis and the mock;
if that fails, the script rolls back too. Each revision's description names its
commit:

```bash
helm history gateway -n gateway
helm rollback gateway <revision> -n gateway --wait   # or deploy.sh with the earlier SHA
```

A `helm upgrade` by hand without the image tags puts the Deployments back on
the moving tags; `deploy.sh` puts them on a commit again.

### Moving a cluster from the Kustomize build to Helm (once)

Before the chart, the cluster ran the same objects from `kubectl apply -k`.
Helm won't take over objects it didn't create, so these are deleted and the
release is installed in their place. The namespace and the Secret stay. The
gateway is down for about a minute, and Redis starts empty, which costs one
rate-limit window and a cold cache. On the server, once CD has published the
commit that brought the chart:

```bash
cd ~/api-gateway && git pull   # deploy.sh itself changed: run the new one
kubectl -n gateway delete deployment gateway redis mock-service
kubectl -n gateway delete service gateway redis mock-service
kubectl -n gateway delete pvc redis-data
kubectl -n gateway delete networkpolicy default-deny-ingress default-deny-egress \
  gateway-allow-http gateway-allow-egress redis-allow-gateway mock-service-allow-gateway
kubectl -n gateway get configmap -o name | grep '^configmap/gateway-config-' \
  | xargs -r kubectl -n gateway delete
scripts/deploy.sh <sha>
```

Helm could also adopt the running objects in place (`--take-ownership`). Helm
4 applies changes server-side, though, and objects last written by
`kubectl apply` would keep kubectl as a co-owner of their fields: a field later
removed from the chart would stay on the cluster. With nothing public behind
the gateway and Redis holding only throwaway state, a clean install is the
simpler of the two. With automatic deploys on, the first CD run after the merge
fails on the old objects before changing anything, and the steps above are
still the way through.

### Automatic deploys (optional)

The `deploy` job in `cd.yml` runs the same script over SSH after each publish.
It stays off until it has been set up:

1. Clone the repository on the server for the script to read the chart from,
   and install the script itself:
   `git clone https://github.com/DimitriosDalaklidhs/api-gateway ~/api-gateway`
   `sudo install -m 755 ~/api-gateway/scripts/deploy.sh /usr/local/bin/deploy-gateway`
   The installed copy is what runs, so a change to `deploy.sh` in the repository
   reaches the server only when someone installs it again.
2. Make a key pair for GitHub and allow the public half to run that script and
   nothing else, with a line like this in `~/.ssh/authorized_keys` on the server:

   ```
   restrict,command="/usr/local/bin/deploy-gateway" ssh-ed25519 AAAA... github-actions-deploy
   ```

   `restrict` turns off terminals and forwarding. `command=` replaces whatever
   the client asks to run and passes it to the script as `SSH_ORIGINAL_COMMAND`,
   so a stolen key can roll the cluster to a published commit on `main` and do
   nothing more. The script accepts 7 hex characters and nothing else.
3. In the repository settings, add the secrets `DEPLOY_SSH_KEY` (the private
   half), `DEPLOY_TARGET` (`user@host`) and `DEPLOY_KNOWN_HOSTS` (the output of
   `ssh-keyscan -t ed25519 <host>`), and the variable `DEPLOY_ENABLED` = `true`.

The script runs without a login shell, so `helm` has to reach the cluster
there. If it needs `KUBECONFIG`, or the clone lives somewhere other than `~/api-gateway`,
set them in the same line:
`command="KUBECONFIG=/home/<user>/.kube/config REPO=/srv/api-gateway /usr/local/bin/deploy-gateway"`.

### Public entrance (optional)

Off by default: the gateway is reached with `kubectl port-forward`, and
nothing of it listens publicly. The chart's `ingress` values put k3s's Traefik
in front of it:

- **An allowlist of paths.** Only `/users`, `/orders`, `/mock/users` and
  `/mock/orders` are routed. `/admin`, `/metrics`, `/auth/token` (which signs a
  token for anyone), `/public` (nothing serves it in the cluster) and the mock's
  test helpers under `/mock/mock` get Traefik's 404.
- **HTTPS only**, with a Let's Encrypt certificate that cert-manager requests
  and renews.
- **Bodies over 10 MiB get 413 from Traefik.** The gateway reads a whole body
  into memory before forwarding it; one 200 MB POST took it from 76 MB to 468 MB.
- **Limits and bans stay per client.** Behind Traefik, every connection comes
  from Traefik's pod. The gateway now takes the client's address from
  `X-Forwarded-For` on connections from the pod network. That is safe because
  only Traefik and Prometheus may connect to it, and Traefik deletes any
  `X-Forwarded-For` the client sent before adding the address it saw.

To turn it on:

```bash
# Once per cluster: cert-manager from its own Helm chart, with its CRDs, then
# the certificate issuer and the Traefik setting that keeps client addresses
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version v1.21.3 --namespace cert-manager --create-namespace \
  --set crds.enabled=true --wait
kubectl apply -f k8s/cluster-setup.yaml
```

Then point a DNS record for a domain at the server, set `enabled: true` and the
domain as `host` under `ingress` in `deploy/hetzner.yaml`, and deploy as usual.
`deploy.sh` applies that file on every deploy, so the entrance stays on. Each
request's log line has a `client_ip`; on your own requests it should be your
address, not one starting with `10.42.`

### Kubernetes design notes

- **Liveness and readiness are different endpoints.** `/admin/live` touches
  nothing but the process. `/admin/health` pings Redis and returns 200 even when
  Redis is unreachable, because the gateway serves without it. With liveness on
  the endpoint that waits for Redis, a Redis stall fails the probe, and
  Kubernetes restarts pods that had nothing wrong with them.
- **Every pod is locked down.** A non-root UID, a read-only root filesystem, no
  capabilities, no privilege escalation, and no Kubernetes API token for the
  pods that never call the API. The gateway logs to stdout only.
  `scripts/smoke-test.sh` starts the images under the same constraints with
  Docker, and CI runs it on every change.
- **Network policies deny by default, in and out.** Redis and the mock service
  accept connections from gateway pods only, Prometheus from Grafana only,
  Alertmanager from Prometheus only, and the gateway's port stays open to the
  cluster, or to Traefik and Prometheus only with the public entrance. Going
  out, the gateway may reach DNS, Redis and the mock service and nothing else,
  and Redis and the mock may reach nothing; a new downstream needs its own rule. The monitoring namespace keeps outgoing traffic open, since
  Prometheus needs the Kubernetes API and Alertmanager the internet. k3s enforces
  the policies with its built-in controller; a cluster whose network plugin does
  not implement NetworkPolicy ignores them.
- **Redis has a password and a memory cap.** The cap sits below the container's
  memory limit, and only keys with an expiry can be evicted (cache entries and
  counters), so memory pressure cannot close an open breaker.
- **Redis uses `strategy: Recreate`.** A ReadWriteOnce volume mounts on one node
  at a time, so a rolling update would wait forever for the old pod to release it.
- **A config change rolls the pods by itself.** The gateway's pod template
  carries a hash of `config.yaml` as an annotation. A new config is a new pod
  template, so the pods roll; the `subPath` mount, which never sees ConfigMap
  updates, doesn't have to.
- **A rollback is the whole release.** Every deploy is a Helm revision that
  holds all of the chart's objects. `helm rollback`, and `--rollback-on-failure`
  in `deploy.sh`, put back the ConfigMap, the network policies and the Ingress
  as they were, not only the pod templates the way `kubectl rollout undo` does.
  The cluster test rolls back from the public entrance and checks that the
  gateway's network policy opened up again.
- **Ready is not working.** The gateway reports ready without Redis, so a
  deploy can pass every readiness probe and still have no rate limits.
  `helm test` sends a request through the gateway to Redis and another to the
  mock; `deploy.sh` rolls back when it fails. The test pod is denied the
  network like every other pod, so it brings two network policies that exist
  only while it runs.
- **Helm applies changes server-side.** Helm 4 sends each object to the API
  server with server-side apply, so Kubernetes tracks which fields Helm owns:
  a field removed from the chart is removed from the cluster. `deploy.sh` passes
  `--force-conflicts`, so a field changed by hand (`kubectl scale`, `kubectl
  edit`) goes back to what the repository says, as it did with `kubectl apply`.
- **Pods keep serving for 10 s after they are told to stop.** Traefik and
  kube-proxy hear that a pod is going away a moment after the pod does, and
  keep sending it requests until then. Without the wait, uvicorn closed its
  port first, and every rolling update failed a few requests with 502. The
  cluster test caught it, and now restarts the gateway under traffic and fails
  on any error.
- **There is no `depends_on`.** Gateway pods can start before Redis is ready;
  they report degraded until it answers, then recover. The system converges
  rather than sequences.
- **Redis persistence is optional here.** AOF is on so the PVC does something,
  but the data is rate-limit counters and cache: losing it costs one window and
  a cold cache. Compose runs Redis with persistence off for that reason.

## Shared state across replicas

Breaker state lives in Redis, so a breaker tripped through one gateway pod is
open on all of them.

```bash
kubectl -n gateway scale deploy/gateway --replicas=4

# Failure mode is in-memory on each mock pod, so set it on every one
for p in $(kubectl -n gateway get pods -l app=mock-service -o name); do
  kubectl -n gateway exec $p -- \
    curl -sX POST "http://localhost:8010/mock/failure-mode?enabled=true&rate=1.0&status=503"
done

# With the port-forward from Quick start running. POSTs skip the cache and aren't
# retried, so each one is exactly one failure (threshold is 5); the 6th is rejected
for i in $(seq 1 6); do
  curl -s -o /dev/null -X POST -H 'Content-Type: application/json' -d '{"name":"demo"}' \
    http://localhost:8000/mock/users
done

# Every replica reports OPEN, including the ones that never saw a failure
for p in $(kubectl -n gateway get pods -l app=gateway -o name); do
  kubectl -n gateway exec $p -- curl -s http://localhost:8000/admin/circuit-breakers
done
```

## Monitoring

The gateway serves Prometheus metrics at `/metrics`:

| Metric | Meaning |
|---|---|
| `http_requests_total{handler,method,status}` | Requests by status class (2xx/4xx/5xx) |
| `http_request_duration_highr_seconds` | Latency histogram, for p50/p95/p99 |
| `gateway_circuit_breaker_state{route,target}` | 0 = CLOSED, 1 = HALF_OPEN, 2 = OPEN |
| `gateway_circuit_breaker_failures{route,target}` | Failed requests counted toward opening |
| `gateway_redis_up` | Whether the replica could read breaker state from Redis |

Breaker gauges are read from Redis at scrape time, so every replica reports the
same shared state. Health probes and scrapes are left out of the HTTP metrics.

`k8s/monitoring/` is sized for the 4 GB node:

- **Prometheus** finds gateway pods by their `prometheus.io/*` annotations and
  scrapes each replica directly rather than through the Service, which would hit
  a random pod each time. Its RBAC is a Role that can only list pods in the
  `gateway` namespace. 15s scrapes, 3 days / 1 GB retention, `emptyDir` storage.
- **Alertmanager** receives the alerts Prometheus fires, groups them, and sends
  them to a Discord channel through a webhook. Silences live in `emptyDir`,
  like Prometheus's history.
- **Grafana** is provisioned entirely from code: the datasource and an
  *API Gateway* dashboard with request rate, 5xx rate, latency percentiles,
  breaker state per route, Redis status and traffic per replica.

None of them is exposed publicly. Grafana is reached through an SSH tunnel:

```bash
kubectl apply -f k8s/monitoring/00-namespace.yaml
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=password="$(openssl rand -base64 18)"
# Optional: where alerts go. A Discord channel's webhook URL
# (Channel settings > Integrations > Webhooks)
kubectl create secret generic alertmanager-discord -n monitoring \
  --from-literal=webhook-url='https://discord.com/api/webhooks/...'
kubectl apply -f k8s/monitoring/

# On your PC: tunnel port 3000 to the server
ssh -L 3000:localhost:3000 <user>@<server>
# In that SSH session
kubectl -n monitoring port-forward svc/grafana 3000:3000
# Open http://localhost:3000 and sign in as admin
```

Run the shared-state demo above and the dashboard shows the 5xx rate spike and
the breaker turn red on `/mock`, `/users` and `/orders`. All three routes point
at `mock-service`, and breakers are per downstream, so they share one.

### Alerts

Prometheus evaluates six rules, kept next to its config in
`k8s/monitoring/10-prometheus.yaml` and checked by `promtool` on every change:

| Alert | Fires when |
|---|---|
| `GatewayDown` | No replica has answered a scrape for 2 minutes |
| `GatewayReplicaDown` | One replica has not answered a scrape for 5 minutes |
| `GatewayHighErrorRate` | More than 5% of responses have been 5xx for 5 minutes |
| `GatewayHighLatency` | p95 latency has been above 1 s for 10 minutes |
| `CircuitBreakerOpen` | A downstream's breaker has been open for 2 minutes |
| `GatewayRedisUnreachable` | A replica has been unable to reach Redis for 2 minutes, so it is failing open |

They show on Prometheus's Alerts page
(`kubectl -n monitoring port-forward svc/prometheus 9090:9090`), and the
firing ones go to Alertmanager, which sends them to Discord: grouped by alert,
repeated every 4 hours while they keep firing, and once more when they
resolve. While `GatewayDown` fires, the per-replica `GatewayReplicaDown`
messages are held back. Without the `alertmanager-discord` Secret, Alertmanager
still lists them (`kubectl -n monitoring port-forward svc/alertmanager 9093:9093`)
and logs each message it could not send. Its config is checked by `amtool` on
every change.

## Configuration

Everything lives in `gateway/config.yaml`; environment variables override it.
Under Kubernetes the same file becomes the gateway's ConfigMap (the chart gets
it with `--set-file config=gateway/config.yaml`), so there is one copy. `logging.file` is `null`, which
logs to stdout only, in Compose and in the cluster alike.

```yaml
routes:
  - path: "/payments"          # matched by prefix
    target: "http://pay-service:8005"
    rate_limit: 30             # requests per window per IP on this route; default_limit if left out
    strip_prefix: false        # true forwards /payments/invoices as /invoices
    methods: ["GET", "POST"]
    auth_required: true        # require a Bearer JWT

rate_limiting:
  default_limit: 100           # for routes that set no rate_limit
  window_seconds: 60
  ban_duration_seconds: 300    # for a ban requested without a duration

circuit_breaker:
  failure_threshold: 5         # failed requests in a row before OPEN; retries count once
  recovery_timeout_seconds: 30 # time in OPEN before HALF_OPEN
  half_open_max_calls: 3       # probes allowed in HALF_OPEN
```

| Variable | Overrides |
|---|---|
| `REDIS_HOST`, `REDIS_PORT` | Redis address |
| `REDIS_PASSWORD` | Redis password (a Secret under Kubernetes) |
| `JWT_SECRET_KEY` | JWT signing key (a Secret under Kubernetes); at least 32 bytes for HS256. Unset, the gateway signs with a random key that lasts until it restarts, and logs a warning |

Two things that break routes silently:

- `strip_prefix` must match what the downstream serves, or every request 404s.
- `target` is a hostname that must resolve where the gateway runs (a Compose
  service or Kubernetes Service name). Renaming the Service breaks the route.

Rate limits key on the TCP peer address, never on `X-Forwarded-For`, which the
client controls. By default uvicorn trusts that header from 127.0.0.1, which is
where `kubectl port-forward` traffic comes from, so the image runs it with
`--no-proxy-headers`. The public entrance swaps that flag for
`--proxy-headers --forwarded-allow-ips=10.42.0.0/16`, k3s's pod network, and
lets only Traefik and Prometheus connect, so Traefik's header is the one
believed.

## API reference

```bash
# Get a JWT (demo: any username and password are accepted)
curl -X POST http://localhost:8000/auth/token \
  -H "Content-Type: application/json" -d '{"username": "alice", "password": "any"}'
curl http://localhost:8000/users -H "Authorization: Bearer <token>"

# Proxy through the unauthenticated /mock route
curl http://localhost:8000/mock/users
curl http://localhost:8000/mock/orders
curl "http://localhost:8000/mock/mock/slow?delay=3"   # mock's own helpers sit under its /mock prefix

# Admin
curl http://localhost:8000/admin/live                                  # liveness: the process answers
curl http://localhost:8000/admin/health                                # readiness: also reports Redis
curl http://localhost:8000/admin/routes                                # the route table in effect
curl http://localhost:8000/admin/circuit-breakers
curl -X POST http://localhost:8000/admin/circuit-breakers/reset
curl -X POST http://localhost:8000/admin/circuit-breakers/http%3A%2F%2Fmock-service%3A8010/reset  # one target
curl http://localhost:8000/admin/rate-limit/1.2.3.4                    # counters per route, ban status
curl -X POST http://localhost:8000/admin/rate-limit/1.2.3.4/reset      # clear its counters on every route
curl -X POST "http://localhost:8000/admin/rate-limit/1.2.3.4/ban?duration=600"   # seconds, up to 30 days
curl -X DELETE http://localhost:8000/admin/rate-limit/1.2.3.4/ban      # lift the ban early
curl -X POST "http://localhost:8000/admin/cache/invalidate?pattern=/users*"
curl -X POST "http://localhost:8000/admin/cache/invalidate?pattern=*"  # everything

# Failure injection on the mock service (Compose / local)
curl -X POST "http://localhost:8010/mock/failure-mode?enabled=true&rate=0.7&status=503"
curl -X POST "http://localhost:8010/mock/failure-mode?enabled=false"
```

Response headers:

| Header | Meaning |
|---|---|
| `X-Request-ID` | The client's ID if it sent one of up to 128 letters, digits and `._:-`, else a new UUID; forwarded downstream and logged |
| `X-RateLimit-Limit` / `X-RateLimit-Remaining` | Limit for this route and requests left in the window |
| `X-Response-Time-Ms` | Gateway latency |
| `X-Cache` | `HIT` when served from the cache |
| `Retry-After` | On a 429: seconds until the window ends |

Errors the gateway's own code answers with have one JSON body,
`{"error": "..."}`, with `retry_after` added on a 429. (A malformed request to
one of the gateway's own endpoints gets FastAPI's validation error instead.) A
path containing a `.` or `..` segment is refused with 400: the route's limit,
methods and auth are chosen from the path as sent, and an HTTP client would
collapse `/users/../orders` to `/orders` on the way upstream.

## Tests

```bash
cd gateway
pip install -r requirements-dev.txt
pytest tests/ -v   # 72 passed, 2 skipped
```

Most tests fake Redis in memory, so no infrastructure is needed. Two tests run
the Lua script and the circuit breaker against a real Redis, because a fake
can't run Lua or expire keys. They're skipped unless one is reachable: CI
provides one, and locally `REDIS_HOST=localhost` with Redis running brings the
count to 74.

Coverage: rate limiter (per-route limits and the default, block, ban and unban,
reset, `Retry-After`, fail-open), every breaker transition including recovery
after a quiet period, probe limits and fail-open, proxy forwarding, retries,
retry exhaustion and which methods get retried, one breaker failure per
request, paths forwarded as sent and repeated headers kept, the cache (keys per
caller, binary bodies, responses not meant for sharing, invalidation by path),
JWT create/decode/reject, the Redis client's cooldown after a failure, and
integration tests for the probes, tokens, unknown routes and dot segments,
spoofed `X-Forwarded-For`, request-ID propagation including on a 500,
`/metrics`, bans, per-target breaker reset and a Redis outage.

The images get their own test. `scripts/smoke-test.sh` builds both, starts
Redis, the mock and the gateway with Docker under the constraints the pods have
(UID, read-only filesystem, no capabilities, Redis password, and
`gateway/config.yaml`, which is what the ConfigMap holds) and sends a request
through all three.

The chart gets one too. `scripts/cluster-test.sh` builds both images,
starts a throwaway k3s cluster with k3d (k3s inside Docker), installs the chart
and the monitoring stack, and checks what only a real cluster can show:

- The pods start under their constraints, the gateway reaches Redis and the
  mock, and `helm test` passes, then passes again with the gateway closed to
  the cluster behind the public entrance.
- Network policies: from another namespace, Redis and the mock are blocked;
  from a gateway pod, the internet is blocked. A pod with no policy reaches the
  internet, so a block is the policy's doing.
- The public entrance, switched on: the listed paths are routed and the rest
  get 404, an 11 MiB body gets 413, the gateway records neither a forged
  `X-Forwarded-For` nor Traefik's own address, and other namespaces can no
  longer reach the gateway.
- A rolling restart of the gateway under traffic: every request through Traefik
  succeeds while the pods are replaced.
- Prometheus scrapes both gateway replicas through the narrowed policy, and
  reaches Alertmanager.
- `helm rollback` to the first revision removes the public entrance again: the
  Ingress is gone and other namespaces reach the gateway once more.

It writes its own kubeconfig, so it can never act on another cluster, and it
deletes the cluster at the end. It needs Docker, k3d, kubectl, Helm, curl, jq
and openssl.

## CI/CD

**CI** runs on every push to `main` or `dev` and on pull requests, in two jobs.
One has a Redis 7 service container for the real-Redis tests, Python 3.12.14
(the same as the image), `ruff` lint, then the test suite. The other lints the
Dockerfiles with `hadolint`, builds both images and runs the smoke test above,
so an image that does not build, or that only works as root, never reaches CD.

**Infra checks** run on the same events but do not gate CD: `helm lint
--strict`, then `kubeconform` in strict mode over the rendered chart, both
without and with the public entrance, and over the cluster setup file and the
monitoring manifests, with
Traefik's, cert-manager's and k3s's own kinds checked against schemas from the
CRDs catalog; `promtool` on the Prometheus config and alert rules and `amtool`
on the Alertmanager config, each taken out of its ConfigMap first; the cluster
test above, in a job of its own; and `terraform fmt` and `validate`.

**Image scan** runs Trivy against the gateway image on changes and every
Monday, and fails on HIGH or CRITICAL findings that have a fix. It is on a
schedule because vulnerabilities are published for packages that did not
change, and outside CI so that it cannot turn the release pipeline red with no
commit behind it. Its first run failed on eight such findings, all in Debian
packages that came with the Python base image, which is rebuilt only every few
weeks. The Dockerfiles now install Debian's security updates at build time.

**CD** runs after CI succeeds on a push to `main`, on the exact commit CI tested.
It builds the gateway and mock images, runs the same Trivy scan on both, and only
if both pass pushes them to GHCR with a moving tag and a SHA tag. So a release
does have a commit behind it, and a fixable HIGH or CRITICAL finding stops it
before anything is published. The push is authenticated by the workflow's own
`GITHUB_TOKEN`, so no registry secrets exist, and only the publish job is allowed
to write packages. Pull requests never publish. The `workflow_run` branch filter
alone would let one through: it matches the branch the CI run came from, so a
fork's branch named `main` passes it. The job also checks the event and repository.
A second job can then deploy the commit; see "Automatic deploys".

**Pinned versions.** The base image is pinned to `python:3.12.14-slim` and CI
uses the same interpreter, so a rebuild can't change Python underneath the code.
`ruff` is pinned with an explicit rule set in `ruff.toml`, after an unpinned
release turned the build red with no code change. The packages the code
imports are pinned in `requirements.txt`, and so is Starlette, which FastAPI
would otherwise choose; what those pull in beyond that is not. Every action,
GitHub's own included, is pinned to a commit ID: a tag can be moved, and in
March 2026 the tags of the scan action used here were. Dependabot opens a weekly
pull request that moves the IDs forward, to releases at least a week old. No checkout keeps git credentials
behind, since no job pushes with git. `zizmor`, a workflow security linter,
reports nothing; the one rule it is told to skip is `workflow_run` in CD,
which the publish job's checks make safe. Porting
to Kubernetes also caught a startup crash: the image passed
`--log-config /dev/null`, and `logging.config.fileConfig` rejects an empty
file. It now uses `--no-access-log`.

## Infrastructure as code (AWS, reference)

`terraform/` defines the earlier AWS target: an EC2 instance, an ECR repository,
a security group, an IAM instance profile, a budget alert and a CloudWatch alarm.
The AWS account has been decommissioned, and this configuration was never applied;
`init`, `fmt` and `validate` pass without credentials, and the infra checks run
`fmt` and `validate` on every change.

Two choices worth noting:

- **An instance profile instead of static keys.** The instance gets short-lived
  ECR credentials through the metadata service, with IMDSv2 enforced. That
  matters for a service whose job is proxying requests to URLs.
- **`ignore_changes = [ami]`.** The AMI lookup re-resolves on every plan, so a
  new Ubuntu build would otherwise show as an instance replacement.

## Architecture notes

### Request lifecycle

1. Logging middleware assigns or keeps the request ID
2. A path with a `.` or `..` segment is refused
3. Longest-prefix route match, then method check
4. JWT validation, if the route requires it
5. Ban check, then the rate limit (an atomic Lua script)
6. Cache lookup, for GETs
7. Circuit breaker guard, once per request
8. Proxy with retries and backoff, for idempotent methods
9. Breaker update (one outcome per request), cache write, `X-*` headers, response log

### When Redis is down

Rate limits, bans and the circuit breaker fail open, and the cache is bypassed:
traffic keeps flowing without those protections. `/admin/health` reports
`degraded` but still returns 200, so pods stay in rotation, and they recover
by themselves once Redis answers again. Admin endpoints that need Redis return 503.

A Redis that hangs is harder than one that is down, because every command
waits out its timeout before it fails. So after a command times out or cannot
connect, the gateway leaves Redis alone for 5 seconds: commands in that window
fail at once, and then the next one tries for real. Measured locally with Redis
frozen, the first request after each window waited 1 second (the Redis timeout)
and the rest were not slowed; before this, a proxied GET took 21 seconds.

### Why Lua for rate limiting

The limiter increments a counter and sets its expiry on the first hit. Done as
two separate commands, a crash between them leaves a counter with no TTL, and
that client stays limited forever. The Lua script runs both atomically on the
Redis server.

### Circuit breaker

```mermaid
stateDiagram-v2
    [*] --> CLOSED
    CLOSED --> OPEN: failures >= threshold
    OPEN --> HALF_OPEN: recovery timeout elapsed
    HALF_OPEN --> CLOSED: probe succeeds
    HALF_OPEN --> OPEN: probe fails
```

A failure is a client request that ended in a 5xx or no response; its retries
count once. The OPEN → HALF_OPEN check runs on the first request after the
timeout, and the time the breaker opened is stored without an expiry, so a
breaker recovers however long it saw no traffic.

## Known limitations

Infrastructure:

- **Single node.** No control-plane HA and no replicated storage; losing the VPS
  takes everything down. A multi-node setup would add etcd quorum, MetalLB and
  Longhorn.
- **The public entrance has not run on the real server.** The cluster test
  runs it on k3d, but the certificate and the client's real address need a
  domain and the server's own network. Either way `/admin/*` and `/metrics`
  have no auth, which is only acceptable while nothing routes them: any pod in
  the cluster can reach them, or Traefik and Prometheus only with the entrance
  on. Every pod allowed in is also trusted to set `X-Forwarded-For`.
- **Deploys are one command, not zero**, until the optional deploy job is set
  up. The command, or the job, installs a commit's chart, config and images
  together as one Helm revision.
- **Alerts reach Discord only once its webhook Secret exists.** Until then they
  wait on Alertmanager's page for someone to look. Alertmanager itself is one
  replica on the same node it watches: if the node goes down, so does the
  alerting.
- **Prometheus history is ephemeral** (`emptyDir`), a deliberate cost trade-off.
- **The cluster test is not the server, and it does not gate CD.** It runs k3s
  v1.35.11 in Docker on a CI runner, whatever version the server runs. Like the
  other infra checks, a failure does not stop a release.

Gateway:

- **Demo auth.** `/auth/token` issues a token for any credentials, and the
  caller picks its own roles. The gateway checks that a token is valid; nothing
  in it acts on roles.
- **Fixed-window limiting.** A client can send up to twice the limit across a
  window boundary; a sliding window would smooth that out.
- **The limiter protects the downstreams, not the gateway.** Only requests that
  pass the route, method and auth checks are counted. Requests refused before
  that, and the gateway's own endpoints such as `/auth/token`, are not limited.
- **One breaker per downstream, not per route.** Routes that share a target
  share its breaker: enough failures on `/mock` open it for `/users` and
  `/orders` as well.
- **A breaker only opens on failures in a row, at most 60 seconds apart.** A
  downstream that fails once every two minutes never trips it.
- **Breaker transitions aren't atomic.** Each is a read followed by writes, so
  two replicas reaching a transition at the same moment can both act and let an
  extra probe through. A Lua script per transition would close that gap.
- **Timeouts are per attempt.** A downstream that hangs holds a GET for three
  attempts of 5 seconds each plus the backoff between them, about 16.5 seconds
  (measured 91.5 seconds before the timeout came down from 30). A deadline for
  the whole request would need a code change.
- **No upstream connection pooling.** Each proxied request opens a new HTTP
  client, so every call pays for a fresh TCP handshake and for building the
  client, about 12 ms of CPU, mostly its TLS settings. One run on one machine
  left 2,247 sockets in TIME_WAIT after about 2,300 requests. A prototype with
  one shared client went from 54 to 186 requests per second one at a time
  (median 17.3 to 5.1 ms), and from 59 to 219 with 50 at once (median 837 to
  173 ms). It is a code change, so it waits.
- **The cache has one TTL.** It skips responses that are not meant for sharing, but it does not
  read `max-age` or `Vary`: everything it stores lives `default_ttl_seconds`,
  under a key that ignores request headers other than the two credentials.
- **CORS allows any origin, with credentials.** Harmless for an API that takes
  a bearer token; it would not be for one that used cookies.

## Author

**Dimitrios Dalaklidis** · [GitHub](https://github.com/DimitriosDalaklidhs)
