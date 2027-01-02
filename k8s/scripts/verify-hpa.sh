#!/usr/bin/env bash
# Usage: k8s/scripts/verify-hpa.sh
# Read-only: each autoscaler reads the CPU of its pods and can act. Creates no load.
set -euo pipefail
NS=fraud
FAILED=0
value() { kubectl -n "$NS" get hpa "$1" -o jsonpath="$2" 2>/dev/null || true; }
condition() { value "$1" "{.status.conditions[?(@.type==\"$2\")].status}"; }

for name in api-gateway transaction-service risk-management-service ml-service; do
  if [[ -z "$(value "$name" '{.metadata.name}')" ]]; then
    echo "FAIL  $name: no autoscaler (run: make k8s-hpa-up)"; FAILED=1; continue
  fi
  for _ in $(seq 24); do # a new autoscaler needs up to a minute for its first measure
    [[ "$(condition "$name" ScalingActive)" == True ]] && break
    sleep 5
  done
  pods="$(value "$name" '{.status.currentReplicas}')"
  max="$(value "$name" '{.spec.maxReplicas}')"
  cpu="$(value "$name" '{.status.currentMetrics[0].resource.current.averageValue}')"
  target="$(value "$name" '{.spec.metrics[0].resource.target.averageValue}')"
  if [[ "$(condition "$name" ScalingActive)" == True && "$(condition "$name" AbleToScale)" == True && -n "$cpu" ]]; then
    echo "OK    $name: $pods of $max pods, CPU $cpu each (adds a pod above $target)"
  else
    echo "FAIL  $name: $(value "$name" '{.status.conditions[?(@.status=="False")].message}')"
    FAILED=1
  fi
done
if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: autoscaling ready"; else echo "RESULT: FAILED"; exit 1; fi
