#!/usr/bin/env bash
# Usage: k8s/scripts/backup-restore-test.sh
# Takes a backup now from the CronJob definition, then restores it in a throwaway server.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
run() { # job-name
  local status=""
  for _ in $(seq 1 120); do
    status="$(kubectl -n "$NS" get job "$1" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')"
    case "$status" in *Complete*|*Failed*) break ;; esac
    sleep 5
  done
  kubectl -n "$NS" logs "job/$1"
  [[ "$status" == *Complete* ]] || { echo "FAIL  job $1 did not complete"; exit 1; }
}
kubectl -n "$NS" delete job pg-backup-manual pg-restore-test --ignore-not-found --wait >/dev/null
kubectl -n "$NS" create job pg-backup-manual --from=cronjob/pg-backup >/dev/null
run pg-backup-manual
kubectl apply -f k8s/tests/pg-restore-job.yaml >/dev/null
run pg-restore-test
