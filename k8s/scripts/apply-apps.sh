#!/usr/bin/env bash
# Deploy backend application services into namespace fraud.
# Usage: k8s/scripts/apply-apps.sh [service ...]      (default: audit-service)
#
# For each service: checks its images and Secret keys, then (if k8s/apps/<service>-migrate*.yaml
# exists) runs the migration Job to completion, then applies the Deployment and waits for it.
# Passwords are never printed: only Secret key NAMES are checked.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APPS="$ROOT/k8s/apps"
BACKEND="$ROOT/modules/backend"
NS=fraud
K3D_CLUSTER="${K3D_CLUSTER:-fraud}"
TAG="$(git -C "$BACKEND" rev-parse --short HEAD)"
FRONTEND_IMAGE="${FRONTEND_IMAGE:-ghcr.io/ml-fintech-lamport/fraud-frontend:0.1.0}"

SERVICES=("$@")
[ "${#SERVICES[@]}" -eq 0 ] && SERVICES=(audit-service)

fail() { echo "FAIL  $*"; exit 1; }
render() { sed -e "s/__BACKEND_TAG__/$TAG/g" -e "s|__FRONTEND_IMAGE__|$FRONTEND_IMAGE|g" "$1"; }
# The autoscaler decides the number of pods: an update under load must not bring it back to the one of the file.
# 0 means that the services are stopped (restore), and the file applies.
keep_replicas() { # service, manifest on stdin
  local now=""
  if kubectl -n "$NS" get hpa "$1" >/dev/null 2>&1; then
    now="$(kubectl -n "$NS" get deployment "$1" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
  fi
  if [[ "${now:-0}" -gt 0 ]]; then sed "s/^  replicas: .*/  replicas: $now/"; else cat; fi
}

echo "== preconditions"
kubectl get namespace "$NS" >/dev/null 2>&1 || fail "namespace $NS not found (run: make k8s-data-up)"
kubectl -n "$NS" get svc postgres rabbitmq >/dev/null 2>&1 || fail "services postgres/rabbitmq not found (run: make k8s-data-up)"
kubectl -n "$NS" get secret backend-env >/dev/null 2>&1 || fail "secret backend-env not found (run: make k8s-secrets)"
SECRET_KEYS="$(kubectl -n "$NS" get secret backend-env -o json | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin).get("data",{})))')"

for svc in "${SERVICES[@]}"; do
  [ -f "$APPS/$svc.yaml" ] || fail "no manifest k8s/apps/$svc.yaml"
  # every Secret key referenced by the manifests must exist (names only, no values)
  while IFS= read -r key; do
    grep -qx "$key" <<<"$SECRET_KEYS" || fail "secret backend-env has no key $key"
  done < <(cat "$APPS/$svc.yaml" "$APPS"/"${svc%-service}"-migrate.yaml 2>/dev/null | awk '$1=="key:"{print $2}' | sort -u)
  # the private key is mounted with subPath: a missing key name would mount an empty directory
  if grep -q 'secretName: jwt-private-key' "$APPS/$svc.yaml"; then
    kubectl -n "$NS" get secret jwt-private-key -o json 2>/dev/null \
      | python3 -c 'import json,sys; sys.exit(0 if "k1-private.pem" in json.load(sys.stdin).get("data",{}) else 1)' \
      || fail "secret jwt-private-key has no key k1-private.pem (run: make k8s-secrets)"
  fi
  image="fraud/$svc:$TAG"
  [ "$svc" = "frontend" ] && image="$FRONTEND_IMAGE"
  docker image inspect "$image" >/dev/null 2>&1 \
    || fail "image $image not present locally (run: ./k8s/scripts/build-backend-images.sh)"
  node_images="$(docker exec "k3d-$K3D_CLUSTER-agent-0" crictl images 2>/dev/null || true)"
  if ! grep -q "${image%:*}" <<<"$node_images"; then
    echo "WARN  $image not seen in the cluster nodes: if the pod stays in ImagePullBackOff, run ./k8s/scripts/build-backend-images.sh --import"
  fi
done

echo "== configmap jwt-public-keys (public keys only)"
PUB="$BACKEND/.secrets/jwt/public"
[ -d "$PUB" ] || fail "$PUB not found"
if grep -rlq "PRIVATE KEY" "$PUB"; then fail "a private key is in $PUB: refusing to publish it as a ConfigMap"; fi
kubectl -n "$NS" create configmap jwt-public-keys --from-file="$PUB" --dry-run=client -o yaml | kubectl apply -f -

for svc in "${SERVICES[@]}"; do
  migrate="$APPS/${svc%-service}-migrate.yaml"
  if [ -f "$migrate" ]; then
    job="${svc%-service}-migrate"
    echo "== job/$job (runs to completion before $svc starts)"
    kubectl -n "$NS" delete job "$job" --ignore-not-found --wait=true >/dev/null
    render "$migrate" | kubectl apply -f -
    if ! kubectl -n "$NS" wait --for=condition=complete "job/$job" --timeout=240s; then
      echo "---- logs of job/$job"
      kubectl -n "$NS" logs "job/$job" --tail=40 || true
      fail "job $job did not complete"
    fi
  fi

  if grep -q 'name: ml-demo-adapter' "$APPS/$svc.yaml"; then
    echo "== configmap ml-demo-adapter (demo fixture from the backend submodule)"
    fixture="$BACKEND/scripts/fixtures/team_demo_predictor.py"
    [ -f "$fixture" ] || fail "$fixture not found"
    kubectl -n "$NS" create configmap ml-demo-adapter --from-file="$fixture" --dry-run=client -o yaml | kubectl apply -f -
  fi

  if grep -q 'name: simulator-data' "$APPS/$svc.yaml"; then
    echo "== configmap simulator-data (synthetic fixtures from the backend submodule)"
    data="$BACKEND/scripts/fixtures/team-demo"
    [ -f "$data/sample_transactions.jsonl" ] || fail "$data/sample_transactions.jsonl not found"
    kubectl -n "$NS" create configmap simulator-data --from-file="$data" --dry-run=client -o yaml | kubectl apply -f -
  fi

  if grep -q 'name: console-config' "$APPS/$svc.yaml"; then
    echo "== configmap console-config (public console settings from the backend submodule)"
    config="$BACKEND/scripts/fixtures/team-demo/console-config.json"
    [ -f "$config" ] || fail "$config not found"
    kubectl -n "$NS" create configmap console-config --from-file=config.json="$config" --dry-run=client -o yaml | kubectl apply -f -
  fi

  echo "== $svc"
  render "$APPS/$svc.yaml" | keep_replicas "$svc" | kubectl apply -f -
  if ! kubectl -n "$NS" rollout status "deployment/$svc" --timeout=300s; then
    echo "---- diagnostics for $svc"
    kubectl -n "$NS" get pods -l "app=$svc" -o wide || true
    kubectl -n "$NS" logs "deploy/$svc" --tail=40 || true
    kubectl -n "$NS" describe pod -l "app=$svc" | tail -25 || true
    fail "$svc not ready"
  fi
done

echo
kubectl -n "$NS" get pods -l part-of=fraud-platform
echo "APPS UP: ${SERVICES[*]} (next: make k8s-apps-verify)"
