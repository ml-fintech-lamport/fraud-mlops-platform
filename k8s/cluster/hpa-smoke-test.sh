#!/usr/bin/env bash
# hpa-smoke-test.sh
# Deploys a throwaway app with an HPA, generates load, and checks that the HPA
# scales it up. Prints the time needed to scale and diagnostics on failure.
# Cleans up the namespace on exit.
set -euo pipefail

NS="hpa-demo"
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC2329 # called by the EXIT trap below
cleanup() { kubectl delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Prints what is needed to understand a failure BEFORE the namespace is deleted
diagnose() {
  echo "---- diagnostics ----"
  kubectl -n "$NS" get pods -o wide || true
  kubectl -n "$NS" describe pod -l run=php-apache | tail -n 25 || true
  kubectl -n kube-system get deploy metrics-server || true
  echo "---------------------"
}

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$NS" apply -f "$DIR/hpa-smoke-test.yaml" >/dev/null

if ! kubectl -n "$NS" rollout status deployment/php-apache --timeout=300s; then
  echo "FAIL: the pod did not become ready in 5 minutes"
  diagnose
  exit 1
fi

echo ">> Waiting for the HPA to receive CPU metrics (up to 3 min)"
cur=""
for _ in $(seq 1 36); do
  cur=$(kubectl -n "$NS" get hpa php-apache \
        -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || true)
  if [[ -n "$cur" ]]; then break; fi
  sleep 5
done
if [[ -z "$cur" ]]; then
  echo "FAIL: the HPA never received metrics"
  diagnose
  exit 1
fi
echo "   metrics OK, current CPU: ${cur}%"

echo ">> Starting the load generator"
kubectl -n "$NS" run load-generator --image=busybox:1.28 --image-pull-policy=IfNotPresent --restart=Never -- \
  /bin/sh -c "while sleep 0.01; do wget -q -O- http://php-apache >/dev/null; done" >/dev/null

start=$(date +%s)
ready=0
for _ in $(seq 1 60); do
  ready=$(kubectl -n "$NS" get deployment php-apache -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)
  ready=${ready:-0}
  cpu=$(kubectl -n "$NS" get hpa php-apache \
        -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || echo "?")
  printf "   t=%3ss  cpu=%s%%  ready replicas=%s\n" "$(( $(date +%s) - start ))" "${cpu:-?}" "$ready"
  if [[ "$ready" -ge 2 ]]; then
    echo "PASS: the HPA scaled up to $ready replicas in $(( $(date +%s) - start ))s"
    exit 0
  fi
  sleep 5
done
echo "FAIL: no scale-up after 5 minutes"
kubectl -n "$NS" get pods -o wide || true
exit 1
