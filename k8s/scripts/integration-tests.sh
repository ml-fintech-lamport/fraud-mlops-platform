#!/usr/bin/env bash
# Usage: k8s/scripts/integration-tests.sh --confirm
# Post-deployment checks: the three e2e flows, a simulator run and a short k6 run. Writes durable data.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
[[ "${1:-}" == "--confirm" ]] || { echo "writes transactions and audit rows: rerun with --confirm"; exit 2; }
TAG="${BACKEND_TAG:-$(git -C modules/backend rev-parse --short HEAD)}"

cleanup() { kubectl -n "$NS" delete job/sim-quick job/k6-quick configmap/integration-tests --ignore-not-found --wait >/dev/null; }
trap cleanup EXIT

for flow in risk gateway transaction; do
  echo "== e2e $flow"
  "./k8s/scripts/e2e-$flow.sh" --confirm
done

cleanup
kubectl -n "$NS" create configmap integration-tests --from-file=k8s/scripts/sim_quick.py \
  --from-file=k8s/scripts/probe_common.py \
  --from-file=k8s/tests/k6-quick.js >/dev/null
for name in sim-quick k6-quick; do
  echo "== $name"
  sed "s/__BACKEND_TAG__/$TAG/" "k8s/tests/$name-job.yaml" | kubectl apply -f - >/dev/null
  # whichever comes first: a failed Job must not wait for the whole timeout
  state=""
  for _ in $(seq 1 120); do
    state="$(kubectl -n "$NS" get "job/$name" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')"
    case "$state" in *Complete* | *Failed*) break ;; esac
    sleep 2
  done
  kubectl -n "$NS" logs "job/$name" || true
  case "$state" in *Complete*) echo "OK    $name" ;; *) echo "FAIL  $name"; exit 1 ;; esac
done
echo "RESULT: integration tests passed"
