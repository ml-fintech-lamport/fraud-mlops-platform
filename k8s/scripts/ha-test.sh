#!/usr/bin/env bash
# Usage: k8s/scripts/ha-test.sh --confirm [--force] [service ...]   (default: the nine replicated services)
# Deletes ONE pod per service while a Job probes it, and fails on an outage of 30s or more.
#   --force   kill without grace period (crash), instead of a normal deletion
# Only reads through the API; each probed route costs one admin login (one refresh token row).
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
[ "${1:-}" = "--confirm" ] || { echo "this test deletes pods: rerun with --confirm"; exit 2; }
shift
KILL=()
if [ "${1:-}" = "--force" ]; then KILL=(--grace-period=0 --force); shift; fi
SERVICES=("$@")
[ "${#SERVICES[@]}" -gt 0 ] || SERVICES=(api-gateway auth-service customer-service transaction-service
  risk-management-service audit-service notification-service ml-service frontend)
TAG="$(git -C modules/backend rev-parse --short HEAD)"
FAILED=0
cleanup() { kubectl -n "$NS" delete job/ha-probe configmap/ha-probe --ignore-not-found --wait >/dev/null; }
ready_pods() {
  kubectl -n "$NS" get pod -l "app=$1" -o json | python3 -c 'import json,sys
for p in json.load(sys.stdin)["items"]:
    if "deletionTimestamp" not in p["metadata"] and any(c["type"]=="Ready" and c["status"]=="True" for c in p["status"].get("conditions",[])):
        print(p["metadata"]["name"])'
}
trap cleanup EXIT

for svc in "${SERVICES[@]}"; do
  echo "== $svc"
  [ "$(ready_pods "$svc" | grep -c .)" = "2" ] || { echo "FAIL  $svc does not have 2 ready pods, not touching it"; FAILED=1; continue; }
  cleanup
  kubectl -n "$NS" create configmap ha-probe --from-file=k8s/scripts/ha_probe.py >/dev/null
  sed -e "s/__BACKEND_TAG__/$TAG/" -e "s/__TARGET__/$svc/" k8s/tests/ha-probe-job.yaml | kubectl apply -f - >/dev/null
  started=0
  for _ in $(seq 1 60); do
    grep -q '^PROBING' <<<"$(kubectl -n "$NS" logs job/ha-probe 2>/dev/null || true)" && { started=1; break; }
    sleep 1
  done
  [ "$started" = 1 ] || { echo "FAIL  probe did not start"; kubectl -n "$NS" logs job/ha-probe || true; exit 1; }
  sleep 5
  victim="$(ready_pods "$svc" | head -1)"
  t0=$(date +%s)
  kubectl -n "$NS" delete pod "$victim" --wait=false "${KILL[@]}" >/dev/null 2>&1
  echo "INFO  deleted $victim"
  back=""
  for _ in $(seq 1 180); do
    now="$(ready_pods "$svc")"
    if [ "$(grep -c . <<<"$now")" = "2" ] && ! grep -qx "$victim" <<<"$now"; then back=$(( $(date +%s) - t0 )); break; fi
    sleep 1
  done
  [ -n "$back" ] && echo "INFO  two ready pods again after ${back}s" || { echo "FAIL  no second pod after 180s"; FAILED=1; }
  kubectl -n "$NS" wait --for=condition=complete job/ha-probe --timeout=150s >/dev/null 2>&1 || FAILED=1
  kubectl -n "$NS" logs job/ha-probe
done

if [ "$FAILED" -eq 0 ]; then echo "RESULT: every service stayed available"; else echo "RESULT: FAILED"; exit 1; fi
