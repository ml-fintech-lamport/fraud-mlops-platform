#!/usr/bin/env bash
# Usage: k8s/scripts/apply-backup.sh   Creates the script ConfigMap, the volume and the CronJob.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
kubectl -n "$NS" create configmap pg-backup-scripts --from-file=k8s/scripts/pg_backup.sh \
  --from-file=k8s/scripts/pg_restore_test.sh --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f k8s/backup/pg-backup.yaml
