#!/usr/bin/env bash
# Usage: k8s/scripts/apply-ingress.sh
# Opens the console and the API on the published ports of a k3d cluster (k8s/network/ingress.yaml).
# K3D_CLUSTER (default: fraud) names the cluster: the context and the load balancer both come from it, never from the
# current context. HTTP_PORT and HTTPS_PORT are the expected ports of this machine (default: 9080 and 9443).
# Refused while those ports listen on every network interface of the machine: the platform would be reachable
# from the local network. ALLOW_LAN=yes accepts it knowingly.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
CLUSTER="${K3D_CLUSTER:-fraud}"
CONTEXT="k3d-$CLUSTER"
LOADBALANCER="k3d-$CLUSTER-serverlb"
LOCAL='^(127\.0\.0\.1|\[::1\]):'
fail() { echo "FAIL  $*" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }
published() { docker port "$LOADBALANCER" "$1" 2>/dev/null || true; } # container port -> "address:port" lines

echo "== preconditions (cluster $CLUSTER)"
[[ "$(docker inspect --format '{{.State.Running}}' "$LOADBALANCER" 2>/dev/null)" == true ]] \
  || fail "container $LOADBALANCER is not running"
# a context is only a name: its API must be the one that this load balancer publishes
server="$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$CONTEXT\")].cluster.server}")"
[[ -n "$server" ]] || fail "no cluster $CONTEXT in the kubeconfig"
[[ "$(kubectl config view -o jsonpath="{.contexts[?(@.name==\"$CONTEXT\")].context.cluster}")" == "$CONTEXT" ]] \
  || fail "the context $CONTEXT does not point to the cluster $CONTEXT"
[[ "$server" =~ ^https://(0\.0\.0\.0|127\.0\.0\.1|localhost):([0-9]+)$ ]] || fail "$server is not on this machine"
grep -q ":${BASH_REMATCH[2]}\$" <<<"$(published 6443/tcp)" \
  || fail "the context $CONTEXT uses $server, which $LOADBALANCER does not publish"

for pair in "${HTTP_PORT:-9080}:80" "${HTTPS_PORT:-9443}:443"; do
  addresses="$(published "${pair#*:}/tcp")"
  grep -q ":${pair%:*}\$" <<<"$addresses" || fail "$LOADBALANCER does not publish port ${pair%:*} for its port ${pair#*:}"
  if grep -vqE "$LOCAL" <<<"$addresses" && [[ "${ALLOW_LAN:-}" != yes ]]; then
    echo "$addresses" >&2
    fail "this port does not listen on this machine only (docs/runbook.md, Entry point)"
  fi
done
k get ingressclass traefik >/dev/null 2>&1 || fail "no ingress class traefik in this cluster"
k -n "$NS" get service api-gateway frontend >/dev/null || fail "the gateway and the frontend must be deployed first"

k apply -f k8s/network/ingress.yaml
echo "INGRESS UP in $CLUSTER (next: make k8s-ingress-verify)"
