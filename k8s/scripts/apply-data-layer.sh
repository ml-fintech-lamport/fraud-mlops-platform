#!/usr/bin/env bash
# apply-data-layer.sh - deploy namespace, Secrets, PostgreSQL and RabbitMQ in namespace "fraud".
# Usage: k8s/scripts/apply-data-layer.sh [backend-dir]
set -euo pipefail
cd "$(dirname "$0")/../.."
BACKEND_DIR="${1:-${BACKEND_DIR:-modules/backend}}"
NS=fraud
PG_FILE=k8s/data/postgres.yaml
RMQ_FILE=k8s/data/rabbitmq.yaml

for t in kubectl docker; do command -v "$t" >/dev/null || { echo "ERROR: missing tool $t" >&2; exit 1; }; done
kubectl cluster-info >/dev/null 2>&1 || { echo "ERROR: cluster not reachable (k3d cluster start fraud)" >&2; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

echo "== namespace and Secrets"
kubectl apply -f k8s/base/00-namespace.yaml
k8s/scripts/make-secrets.sh "$BACKEND_DIR"

echo "== ConfigMaps (read from the backend repository)"
args=()
for f in "$BACKEND_DIR"/infra/postgres/*.sql k8s/data/postgres/04-mlflow.sql; do
  args+=("--from-file=$(basename "$f")=$f")
done
kubectl -n "$NS" create configmap postgres-initdb "${args[@]}" --dry-run=client -o yaml | kubectl apply -f -

rmq_conf="$BACKEND_DIR/infra/rabbitmq/rabbitmq.conf"
if [ ! -s "$rmq_conf" ]; then printf '# no backend settings\n' > "$TMP/15-backend.conf"; rmq_conf="$TMP/15-backend.conf"; fi
kubectl -n "$NS" create configmap rabbitmq-backend-conf --from-file=15-backend.conf="$rmq_conf" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "== image users"
PG_IMAGE="$(awk '/^[[:space:]]+image:/ {print $2; exit}' "$PG_FILE")"
RMQ_IMAGE="$(awk '/^[[:space:]]+image:/ {print $2; exit}' "$RMQ_FILE")"
PG_UID="$(docker run --rm --entrypoint id "$PG_IMAGE" -u postgres)"
PG_GID="$(docker run --rm --entrypoint id "$PG_IMAGE" -g postgres)"
RMQ_UID="$(docker run --rm --entrypoint id "$RMQ_IMAGE" -u rabbitmq)"
RMQ_GID="$(docker run --rm --entrypoint id "$RMQ_IMAGE" -g rabbitmq)"
for v in "$PG_UID" "$PG_GID" "$RMQ_UID" "$RMQ_GID"; do
  [[ "$v" =~ ^[0-9]+$ ]] || { echo "ERROR: could not read the image user ids" >&2; exit 1; }
done
echo "postgres uid=$PG_UID gid=$PG_GID | rabbitmq uid=$RMQ_UID gid=$RMQ_GID"

render() {
  sed -e "s/__PG_UID__/$PG_UID/g" -e "s/__PG_GID__/$PG_GID/g" \
      -e "s/__RMQ_UID__/$RMQ_UID/g" -e "s/__RMQ_GID__/$RMQ_GID/g" "$1"
}

echo "== workloads"
render "$PG_FILE"  | kubectl apply -f -
render "$RMQ_FILE" | kubectl apply -f -

for s in postgres rabbitmq; do
  echo "== waiting for statefulset/$s"
  if ! kubectl -n "$NS" rollout status "statefulset/$s" --timeout=300s; then
    echo "---- diagnostics for $s ----"
    kubectl -n "$NS" get pods -o wide || true
    kubectl -n "$NS" describe pod "$s-0" | tail -n 30 || true
    kubectl -n "$NS" logs "$s-0" --tail=40 || true
    exit 1
  fi
done
kubectl -n "$NS" get pods,pvc,svc
