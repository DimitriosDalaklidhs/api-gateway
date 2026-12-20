#!/usr/bin/env bash
# Installs the chart from this checkout on a throwaway k3s cluster and checks
# what only a real cluster can show: the pods start under their constraints,
# `helm test` passes, the network policies block what they should, the public
# entrance (ingress.enabled) routes, limits and rewrites requests as described,
# a rolling restart drops no requests, Prometheus scrapes the gateway, and
# `helm rollback` puts a whole earlier revision back. Each check prints "ok"
# or "FAIL".
#
# CI runs it in infra.yml. It runs the same on any machine with Docker, k3d,
# kubectl, helm, curl, jq and openssl. It writes its own kubeconfig, so it never
# touches another cluster, and it deletes the test cluster when it ends.
set -euo pipefail
cd "$(dirname "$0")/.."

cluster=gateway-test
k3s_image=rancher/k3s:v1.35.11-k3s1
https_port="${HTTPS_PORT:-8443}"   # on this machine, forwarded to Traefik's 443
work=$(mktemp -d)
export KUBECONFIG="$work/kubeconfig"

finish() {
  local status=$?
  stop_port_forwards
  if (( status != 0 )) && [[ -s $KUBECONFIG ]]; then
    printf '\n== State at the failure\n'
    kubectl get pods -A -o wide || true
    kubectl get events -A --sort-by=.lastTimestamp | tail -25 || true
    kubectl -n gateway logs -l app=gateway --tail=20 --prefix || true
    helm -n gateway history gateway || true
  fi
  k3d cluster delete "$cluster" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$status"
}
trap finish EXIT

section() { printf '\n== %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; exit 1; }
check() {   # check <what> <expected> <actual>
  if [[ $3 == "$2" ]]; then
    printf 'ok    %s\n' "$1"
  else
    printf 'FAIL  %s\n      expected: %s\n      got:      %s\n' "$1" "${2//$'\n'/ | }" "${3//$'\n'/ | }"
    exit 1
  fi
}
retry() {   # retry <seconds> <command...>: until the command succeeds
  local deadline=$((SECONDS + $1)); shift
  until "$@"; do
    (( SECONDS < deadline )) || return 1
    sleep 2
  done
}
port_forward() {   # port_forward <namespace> <service> <port>, in the background
  local port=$3
  kubectl -n "$1" port-forward "svc/$2" "$port:$port" >/dev/null 2>&1 &
  answers() { curl -s -o /dev/null "localhost:$port"; }
  retry 30 answers || fail "port-forward to $2 never answered"
}
stop_port_forwards() {
  # shellcheck disable=SC2046  # one PID per word
  kill $(jobs -p) 2>/dev/null || true
  wait 2>/dev/null || true
}

# Tries to open a TCP connection to each host:port and prints whether it got
# through. A name that doesn't resolve is an error, never "blocked"; a refused,
# unreachable or unanswered connection is "blocked".
probe_py='
import socket, sys
for target in sys.argv[1:]:
    host, port = target.rsplit(":", 1)
    socket.getaddrinfo(host, int(port))
    try:
        socket.create_connection((host, int(port)), timeout=3).close()
        print(target, "open")
    except OSError:
        print(target, "blocked")
'
# Runs it in a pod in the default namespace, which has no network policies
probe_from_outside() {
  local name="probe-$RANDOM" phase=""
  kubectl -n default run "$name" --image=gateway:ci --image-pull-policy=Never \
    --restart=Never --command -- python -c "$probe_py" "$@" >/dev/null
  for _ in $(seq 60); do
    phase=$(kubectl -n default get pod "$name" -o jsonpath='{.status.phase}')
    [[ $phase == Succeeded || $phase == Failed ]] && break
    sleep 1
  done
  kubectl -n default logs "$name"
  kubectl -n default delete pod "$name" --wait=false >/dev/null
  [[ $phase == Succeeded ]]
}
lines() { printf '%s\n' "$@"; }

section "Build both images"
docker build -q -t gateway:ci -f gateway/Dockerfile gateway/
docker build -q -t mock:ci -f gateway/Dockerfile.mock gateway/

section "Start k3s ($k3s_image) and load the images"
k3d cluster delete "$cluster" >/dev/null 2>&1 || true   # left over from an interrupted run
k3d cluster create "$cluster" --image "$k3s_image" --port "$https_port:443@loadbalancer" \
  --kubeconfig-update-default=false --wait --timeout 180s
k3d kubeconfig get "$cluster" > "$KUBECONFIG"
k3d image import gateway:ci mock:ci --cluster "$cluster"

# The chart from this checkout, with the images built above: they are already
# in the cluster, and pulling them would fail. `helm upgrade --install` waits
# until every pod is ready; the public entrance is switched with --set below.
release=(gateway charts/api-gateway --namespace gateway
  --set-file config=gateway/config.yaml
  --set gateway.image.repository=gateway --set-string gateway.image.tag=ci
  --set gateway.image.pullPolicy=Never
  --set mockService.image.repository=mock --set-string mockService.image.tag=ci
  --set mockService.image.pullPolicy=Never
  --wait --timeout 5m)

helm_test() {   # helm_test <what>: the chart's end-to-end test, with its output
  if helm test gateway --namespace gateway --logs --timeout 2m; then
    printf 'ok    %s\n' "$1"
  else
    fail "$1"
  fi
}

section "Install the chart without the public entrance, and the monitoring stack"
kubectl create namespace gateway
kubectl apply -f k8s/monitoring/00-namespace.yaml
kubectl -n gateway create secret generic gateway-secret \
  --from-literal=JWT_SECRET_KEY="$(openssl rand -hex 32)" \
  --from-literal=REDIS_PASSWORD="$(openssl rand -hex 16)"
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=password="$(openssl rand -hex 16)"
helm upgrade --install "${release[@]}"
kubectl apply -f k8s/monitoring/
for deployment in prometheus alertmanager grafana; do
  kubectl -n monitoring rollout status "deploy/$deployment" --timeout=180s
done

section "The gateway works"
port_forward gateway gateway 8000   # port-forward is never blocked by a network policy
check "it reaches Redis" ok "$(curl -fsS localhost:8000/admin/health | jq -r .redis)"
check "it reaches the mock" 200 "$(curl -s -o /dev/null -w '%{http_code}' localhost:8000/mock/users)"
stop_port_forwards
helm_test "helm test passes: a pod reaches Redis and the mock through the gateway"
check "the test's own network policies are gone again" "" \
  "$(kubectl -n gateway get networkpolicy gateway-test-egress gateway-allow-test --ignore-not-found -o name)"

section "Network policies"
# 1.1.1.1 is a control: a pod with no policy reaches the internet, so a block
# from a gateway pod is the policy's doing
check "from another namespace: the gateway is open, Redis and the mock are not" \
  "$(lines 'gateway.gateway:8000 open' 'redis.gateway:6379 blocked' 'mock-service.gateway:8010 blocked' '1.1.1.1:443 open')" \
  "$(probe_from_outside gateway.gateway:8000 redis.gateway:6379 mock-service.gateway:8010 1.1.1.1:443)"
check "from a gateway pod: Redis and the mock are open, the internet is not" \
  "$(lines 'redis:6379 open' 'mock-service:8010 open' '1.1.1.1:443 blocked')" \
  "$(kubectl -n gateway exec deploy/gateway -- python -c "$probe_py" redis:6379 mock-service:8010 1.1.1.1:443)"

section "Upgrade to the public entrance"
# The chart's Middleware needs Traefik's CRDs, which k3s installs in the
# background after it starts
has_traefik_crds() { kubectl get crd middlewares.traefik.io >/dev/null 2>&1; }
has_traefik() { kubectl -n kube-system get deploy traefik >/dev/null 2>&1; }
retry 180 has_traefik_crds || fail "Traefik's CRDs never appeared"
helm upgrade --install "${release[@]}" --set ingress.enabled=true --set ingress.host=api.example.com
# The rollout is done once the new pods are ready, but the old ones serve the
# old settings for 10 s more (preStop in templates/gateway.yaml)
old_pods_gone() { [[ $(kubectl -n gateway get pods -l app=gateway --no-headers | wc -l) -eq 2 ]]; }
retry 60 old_pods_gone || fail "the old gateway pods never went away"
retry 180 has_traefik || fail "Traefik was never deployed"
kubectl -n kube-system rollout status deploy/traefik --timeout=180s

section "The public entrance"
api() {   # api <path> [curl options...]: through Traefik, prints the status code
  local path=$1; shift
  curl -sk -o /dev/null -w '%{http_code}' --resolve "api.example.com:$https_port:127.0.0.1" \
    "$@" "https://api.example.com:$https_port$path"
}
routed() { [[ $(api /mock/users) == 200 ]]; }
retry 60 routed || true   # Traefik picks up a new Ingress within seconds
check "GET /mock/users is routed" 200 "$(api /mock/users)"
check "GET /users is routed, and needs a token" 401 "$(api /users)"
check "GET /admin/health is not routed" 404 "$(api /admin/health)"
check "GET /metrics is not routed" 404 "$(api /metrics)"
check "POST /auth/token is not routed" 404 "$(api /auth/token -X POST)"
check "GET /mock/mock/failure-mode is not routed" 404 "$(api /mock/mock/failure-mode)"
check "a small POST goes through" 201 \
  "$(api /mock/users -X POST -H 'Content-Type: application/json' -d '{"name":"ci"}')"
head -c $((11 * 1024 * 1024)) /dev/zero > "$work/11MiB"
check "an 11 MiB POST gets 413 from Traefik" 413 \
  "$(api /mock/users -X POST -H 'Content-Type: application/json' --data-binary "@$work/11MiB")"

# Which address does the gateway record for a request that claims to come
# from 6.6.6.6? Not that one, and not Traefik's own: the address Traefik saw.
# The request ID finds the request's log line.
request_id="cluster-test-$RANDOM$RANDOM"
api /mock/orders -H 'X-Forwarded-For: 6.6.6.6' -H "X-Request-ID: $request_id" >/dev/null
logged_client() {
  client=$(kubectl -n gateway logs -l app=gateway --tail=-1 \
    | jq -rR --arg id "$request_id" 'fromjson? | select(.request_id == $id and .event == "request") | .client_ip' \
    | head -1)
  [[ -n $client ]]
}
retry 30 logged_client || fail "no log line for request $request_id"
traefik_ip=$(kubectl -n kube-system get pod -l app.kubernetes.io/name=traefik -o jsonpath='{.items[0].status.podIP}')
check "the client's own X-Forwarded-For is dropped" yes "$([[ $client != 6.6.6.6 ]] && echo yes || echo "no, $client")"
check "the gateway records the client, not Traefik ($traefik_ip)" yes \
  "$([[ $client != "$traefik_ip" ]] && echo yes || echo "no, $client")"

section "A rolling restart under traffic"
# About ten requests a second through Traefik, the whole time the gateway's
# pods are replaced. Every one must succeed.
( while [[ ! -e $work/stop ]]; do api /mock/users; echo; sleep 0.1; done ) > "$work/codes" &
traffic=$!
kubectl -n gateway rollout restart deploy/gateway
kubectl -n gateway rollout status deploy/gateway --timeout=180s
retry 60 old_pods_gone || fail "the old gateway pods never went away"
touch "$work/stop"
wait "$traffic"
printf '      %s requests\n' "$(wc -l < "$work/codes")"
check "none failed while the pods were replaced" "" \
  "$(grep -v '^200$' "$work/codes" | sort | uniq -c | xargs)"

section "Network policies with the public entrance"
check "from another namespace: now the gateway is closed too" \
  "$(lines 'gateway.gateway:8000 blocked' 'redis.gateway:6379 blocked' 'mock-service.gateway:8010 blocked')" \
  "$(probe_from_outside gateway.gateway:8000 redis.gateway:6379 mock-service.gateway:8010)"
# The test brings its own policies, so it still gets through while the
# gateway takes Traefik and Prometheus only
helm_test "helm test passes with the gateway closed to the cluster"

section "Monitoring"
port_forward monitoring prometheus 9090
gateway_targets_up() {
  local up
  up=$(curl -fs 'localhost:9090/api/v1/targets?state=active' \
    | jq '[.data.activeTargets[] | select(.labels.job == "gateway" and .health == "up")] | length')
  [[ $up -ge 2 ]]
}
# Up to two minutes: Prometheus finds new pods, then waits for the next scrape
if retry 120 gateway_targets_up; then
  check "Prometheus scrapes both gateway replicas, through the narrowed policy" yes yes
else
  fail "Prometheus does not scrape both gateway replicas"
fi
check "Prometheus knows its Alertmanager" 1 \
  "$(curl -fsS localhost:9090/api/v1/alertmanagers | jq '.data.activeAlertmanagers | length')"
check "and reaches it through the network policy" OK \
  "$(kubectl -n monitoring exec deploy/prometheus -- wget -qO- -T 5 http://alertmanager:9093/-/ready)"
stop_port_forwards

section "Rolling back"
# Revision 1 had no public entrance. A rollback puts that whole revision back,
# not only the pod templates the way `kubectl rollout undo` did: the Ingress
# goes, and the gateway's network policy opens to the cluster again.
helm rollback gateway 1 --namespace gateway --wait --timeout 5m
retry 60 old_pods_gone || fail "the old gateway pods never went away"
check "the release is at revision 3, a rollback to 1" "Rollback to 1" \
  "$(helm history gateway --namespace gateway --max 1 -o json | jq -r '.[0].description')"
check "the Ingress is gone" "" "$(kubectl -n gateway get ingress gateway --ignore-not-found -o name)"
check "from another namespace: the gateway is open again, Redis and the mock are not" \
  "$(lines 'gateway.gateway:8000 open' 'redis.gateway:6379 blocked' 'mock-service.gateway:8010 blocked')" \
  "$(probe_from_outside gateway.gateway:8000 redis.gateway:6379 mock-service.gateway:8010)"
helm_test "helm test passes on the rolled-back release"

section "All checks passed"
