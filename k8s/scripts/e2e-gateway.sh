#!/usr/bin/env bash
# Usage: k8s/scripts/e2e-gateway.sh   (run from anywhere in the repository)
# Login, one allowed route and one refused route through the gateway. Creates no business data.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
TAG="${BACKEND_TAG:-$(git -C modules/backend rev-parse --short HEAD)}"
cleanup() { kubectl -n "$NS" delete job/e2e-gateway configmap/e2e-gateway --ignore-not-found --wait >/dev/null; }
cleanup
trap cleanup EXIT
kubectl -n "$NS" create configmap e2e-gateway --from-file=k8s/scripts/e2e_gateway.py \
  --from-file=k8s/scripts/probe_common.py >/dev/null
sed "s/__BACKEND_TAG__/$TAG/g" k8s/tests/e2e-gateway-job.yaml | kubectl apply -f - >/dev/null
if ! kubectl -n "$NS" wait --for=condition=complete job/e2e-gateway --timeout=320s >/dev/null; then
  kubectl -n "$NS" logs job/e2e-gateway || true
  echo "RESULT: FAILED"; exit 1
fi
kubectl -n "$NS" logs job/e2e-gateway
echo "RESULT: gateway authentication and roles healthy"
