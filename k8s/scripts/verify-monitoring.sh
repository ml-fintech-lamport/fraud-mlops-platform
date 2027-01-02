#!/usr/bin/env bash
# Usage: k8s/scripts/verify-monitoring.sh
# Read-only: every pod of the platform is scraped, the dashboards are loaded, and the rights stay narrow.
set -euo pipefail
NS=monitoring
FAILED=0
ok() { echo "OK    $*"; }
bad() { echo "FAIL  $*"; FAILED=1; }
prometheus() { # path of its API -> JSON
  kubectl get --raw "/api/v1/namespaces/$NS/services/monitoring-prometheus:9090/proxy/api/v1/$1"
}
# The list of targets and not the "up" series: after a restart, those keep the old pods for 5 minutes.
targets() { # -> "job namespace health" lines
  prometheus 'targets?state=active' | python3 -I -c '
import json, sys
for t in json.load(sys.stdin)["data"]["activeTargets"]:
    print(t["labels"]["job"], t["labels"].get("namespace", "-"), t["health"])'
}

echo "== one target up per running pod"
for _ in $(seq 12); do # a new target is scraped within 30s
  found="$(targets)"
  grep -qv ' up$' <<<"$found" || break
  sleep 5
done
for job in api-gateway auth-service customer-service transaction-service risk-management-service audit-service \
  notification-service ml-service simulator-control rabbitmq; do
  up="$(grep -cx "$job fraud up" <<<"$found" || true)"
  pods="$(kubectl -n fraud get pods -l "app=$job" --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)"
  if [[ "$pods" -gt 0 && "$up" == "$pods" ]]; then ok "$job $up/$pods"; else bad "$job $up/$pods"; fi
done
down="$(grep -v ' up$' <<<"$found" || true)"
if [[ -z "$down" ]]; then ok "no target down"; else bad "targets down: $down"; fi
for job in kubelet kube-state-metrics node-exporter coredns; do
  if grep -q "^$job " <<<"$found"; then ok "$job"; else bad "$job"; fi
done
# count(container_cpu_usage_seconds_total{namespace="fraud"})
cpu="$(prometheus 'query?query=count(container_cpu_usage_seconds_total%7Bnamespace%3D%22fraud%22%7D)')"
if grep -q '"value"' <<<"$cpu"; then ok "CPU of the containers"; else bad "CPU of the containers"; fi

echo "== Grafana and Alertmanager"
for deployment in monitoring-grafana monitoring-operator monitoring-kube-state-metrics; do
  if kubectl -n "$NS" rollout status "deployment/$deployment" --timeout=5s >/dev/null 2>&1; then ok "$deployment"; else bad "$deployment"; fi
done
# asked from inside the pod, with the credentials it already has: they are never read here
loaded="$(kubectl -n "$NS" exec deploy/monitoring-grafana -c grafana-sc-dashboard -- python -I -c '
import base64, json, os, urllib.request
login = os.environ["GRAFANA_API_USERNAME"] + ":" + os.environ["GRAFANA_API_PASSWORD"]
request = urllib.request.Request("http://localhost:3000/api/search?type=dash-db&limit=1000")
request.add_header("Authorization", "Basic " + base64.b64encode(login.encode()).decode())
print("\n".join(item["uid"] for item in json.load(urllib.request.urlopen(request, timeout=10))))' 2>/dev/null || true)"
for file in "$(dirname "$0")"/../../monitoring/dashboards/*.json; do
  uid="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["uid"])' "$file")"
  if grep -qx "$uid" <<<"$loaded"; then ok "dashboard $uid in Grafana"; else bad "dashboard $uid in Grafana"; fi
done
if grep -q '"activeAlertmanagers":\[{' <<<"$(prometheus alertmanagers)"; then
  ok "Prometheus knows Alertmanager"; else bad "Prometheus knows Alertmanager"; fi

echo "== rights"
can() { kubectl auth can-i "$2" "$3" -n "$4" --as="system:serviceaccount:$1" 2>/dev/null || true; }
for account in monitoring:monitoring-operator monitoring:monitoring-prometheus monitoring:monitoring-grafana \
  monitoring:monitoring-kube-state-metrics monitoring-node:monitoring-prometheus-node-exporter; do
  if [[ "$(can "$account" get secrets fraud)$(can "$account" list secrets fraud)$(can "$account" create pods fraud)" == nonono ]]; then
    ok "$account reads no Secret and creates no pod in fraud"; else bad "$account has rights in fraud"; fi
done
operator=monitoring:monitoring-operator
dns="$(for verb in update patch delete; do can "$operator" "$verb" services/kube-dns kube-system; can "$operator" "$verb" endpoints/kube-dns kube-system; done
  for verb in create update patch delete; do can "$operator" "$verb" endpointslices.discovery.k8s.io kube-system; done)"
if [[ "$(sort -u <<<"$dns")" == no ]]; then ok "the operator cannot redirect kube-dns"; else bad "the operator can change kube-dns"; fi
for pair in fraud:baseline monitoring:restricted monitoring-node:privileged; do
  level="$(kubectl get namespace "${pair%:*}" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
  if [[ "$level" == "${pair#*:}" ]]; then ok "${pair%:*} is $level"; else bad "${pair%:*} is ${level:-not set}"; fi
done
other="$(kubectl -n monitoring-node get pods -l app.kubernetes.io/name!=prometheus-node-exporter --no-headers 2>/dev/null | wc -l)"
if [[ "$other" == 0 ]]; then ok "only node-exporter in monitoring-node"; else bad "$other other pods in monitoring-node"; fi

if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: monitoring as expected"; else echo "RESULT: FAILED"; exit 1; fi
