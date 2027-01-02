#!/usr/bin/env bash
# Usage: k8s/scripts/apply-ingress.sh
# Opens the console and the API on the published ports of the cluster (k8s/network/ingress.yaml).
# Refused while those ports listen on every network interface of the machine: the platform would be reachable
# from the local network. ALLOW_LAN=yes accepts it knowingly.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
LOADBALANCER="${K3D_LOADBALANCER:-k3d-fraud-serverlb}"
fail() { echo "FAIL  $*" >&2; exit 1; }

echo "== preconditions (context $(kubectl config current-context))"
kubectl get ingressclass traefik >/dev/null 2>&1 || fail "no ingress class traefik in this cluster"
kubectl -n "$NS" get service api-gateway frontend >/dev/null || fail "the gateway and the frontend must be deployed first"
ports="$(docker port "$LOADBALANCER")" || fail "container $LOADBALANCER not found"
open="$(grep -E '^(80|443)/tcp' <<<"$ports" | grep -vE -- '-> (127\.0\.0\.1|\[::1\]):' || true)"
if [[ -n "$open" && "${ALLOW_LAN:-}" != yes ]]; then
  echo "$open" >&2
  fail "these ports listen on every network interface, not only on this machine (docs/runbook.md, Entry point)"
fi

kubectl apply -f k8s/network/ingress.yaml
echo "INGRESS UP (next: make k8s-ingress-verify)"
