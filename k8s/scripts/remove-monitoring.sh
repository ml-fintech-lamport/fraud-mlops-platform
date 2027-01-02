#!/usr/bin/env bash
# Usage: k8s/scripts/remove-monitoring.sh
# Uninstalls the monitoring stack from the current context. Kept: the metrics volume, the Grafana password,
# the namespaces, the rights and the CRDs, so that an installation afterwards finds its data again.
set -euo pipefail
NS=monitoring
# Only the running operator can finish the deletion of these two: helm removes it first and would hang.
kubectl -n "$NS" delete prometheus,alertmanager --all --ignore-not-found --timeout=120s
helm uninstall monitoring --namespace "$NS" --ignore-not-found --wait --timeout 5m
kubectl -n "$NS" get persistentvolumeclaims
