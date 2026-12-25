#!/usr/bin/env bash
# Verifies the MLflow deployment. With --persist, also restarts the pod and checks that the
# experiment and a previously uploaded artifact survive.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
PERSIST=0
[ "${1:-}" = "--persist" ] && PERSIST=1

ok()   { echo "OK    $*"; }
fail() { echo "FAIL  $*"; exit 1; }

# Runs the smoke test inside the pod; prints its OK/FAIL lines; leaves the full output in $out.
run_smoke() {
  out="$(kubectl -n "$NS" exec -i deploy/mlflow -- python - "$@" < k8s/scripts/mlflow-smoke.py 2>&1 || true)"
  echo "$out" | grep -E '^(OK|FAIL)' || true
  if echo "$out" | grep -q '^FAIL' || ! echo "$out" | grep -q '^EXPERIMENT_ID='; then
    echo "$out" | tail -12
    fail "smoke test failed"
  fi
}

echo "== workload"
kubectl -n "$NS" rollout status deployment/mlflow --timeout=60s >/dev/null \
  && ok "deployment/mlflow ready" || fail "deployment/mlflow not ready"
[ "$(kubectl -n "$NS" get pvc mlflow-artifacts -o jsonpath='{.status.phase}')" = "Bound" ] \
  && ok "pvc mlflow-artifacts Bound" || fail "pvc mlflow-artifacts not Bound"
uid="$(kubectl -n "$NS" exec deploy/mlflow -- id -u)"
[ "$uid" = "10001" ] && ok "server runs as uid 10001" || fail "unexpected uid $uid"

# Read the file the server process really uses: a new "kubectl exec" shell does not see its path.
perm="$(kubectl -n "$NS" exec deploy/mlflow -- sh -c 'f=$(tr "\0" "\n" </proc/1/environ | sed -n "s/^MLFLOW_AUTH_CONFIG_PATH=//p"); sed -n "s/^default_permission = //p" "$f"')"
[ "$perm" = "READ" ] && ok "default permission is READ" || fail "default permission is '$perm' (expected READ)"

echo "== database"
tables="$(kubectl -n "$NS" exec postgres-0 -- psql -U postgres -d mlflow -tAc "select count(*) from information_schema.tables where table_name in ('experiments','runs','users')")"
[ "$tables" = "3" ] && ok "tracking tables and auth tables exist in database mlflow" \
  || fail "expected tables not found in database mlflow (count=$tables)"

echo "== server behaviour (inside the pod)"
if [ "$PERSIST" = "1" ]; then run_smoke --keep; else run_smoke; fi

if [ "$PERSIST" = "1" ]; then
  exp_id="$(echo "$out" | sed -n 's/^EXPERIMENT_ID=//p')"
  run_id="$(echo "$out" | sed -n 's/^SMOKE_RUN=//p')"
  token="$(echo "$out" | sed -n 's/^SMOKE_TOKEN=//p')"
  echo "== persistence test: deleting the pod"
  kubectl -n "$NS" delete pod -l app=mlflow --wait=true >/dev/null
  kubectl -n "$NS" rollout status deployment/mlflow --timeout=180s >/dev/null
  run_smoke --expect-experiment-id "$exp_id" --recheck-run "$run_id" --recheck-token "$token"
fi

echo
echo "RESULT: mlflow healthy"
