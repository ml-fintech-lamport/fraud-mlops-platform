#!/usr/bin/env bash
# Deploys the MLflow server in namespace fraud. Idempotent: secrets are created once, never overwritten.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
IMG="mlflow-server:3.18.0"

echo "== preconditions"
kubectl -n "$NS" get statefulset postgres >/dev/null || { echo "postgres is not deployed (run make k8s-data-up)"; exit 1; }
kubectl -n "$NS" get secret mlflow-db -o json | jq -e '.data | has("MLFLOW_DB_PASSWORD")' >/dev/null \
  || { echo "secret mlflow-db has no MLFLOW_DB_PASSWORD key"; exit 1; }
docker image inspect "$IMG" >/dev/null 2>&1 || { echo "image $IMG not found (run make k8s-mlflow-build)"; exit 1; }

echo "== secret mlflow-auth (created once, never overwritten)"
if kubectl -n "$NS" get secret mlflow-auth >/dev/null 2>&1; then
  echo "secret/mlflow-auth (kept)"
else
  admin_pw="$(openssl rand -hex 24)"
  flask_key="$(openssl rand -hex 32)"
  kubectl -n "$NS" create secret generic mlflow-auth --from-env-file=<(printf \
    'MLFLOW_AUTH_ADMIN_USERNAME=admin\nMLFLOW_AUTH_ADMIN_PASSWORD=%s\nMLFLOW_FLASK_SERVER_SECRET_KEY=%s\n' \
    "$admin_pw" "$flask_key") >/dev/null
  unset admin_pw flask_key
  echo "secret/mlflow-auth (generated)"
fi

echo "== workloads"
kubectl apply -f k8s/mlflow/mlflow.yaml

echo "== waiting for deployment/mlflow"
if ! kubectl -n "$NS" rollout status deployment/mlflow --timeout=300s; then
  echo "---- diagnostics for mlflow ----"
  kubectl -n "$NS" get pods -l app=mlflow -o wide || true
  kubectl -n "$NS" describe pod -l app=mlflow | tail -30 || true
  kubectl -n "$NS" logs deployment/mlflow --tail=40 || true
  echo "MLFLOW NOT READY"
  exit 1
fi
kubectl -n "$NS" get pods,pvc,svc -l app=mlflow
echo "MLFLOW UP (next: make k8s-mlflow-verify)"
