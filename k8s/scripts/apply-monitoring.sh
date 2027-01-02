#!/usr/bin/env bash
# Usage: k8s/scripts/apply-monitoring.sh
# Installs or updates Prometheus, Alertmanager and Grafana (kube-prometheus-stack) in the current context.
# The chart archive is checked against a pinned checksum. Nothing is exposed outside the cluster.
# The Grafana password is generated once, straight into a Secret, and never printed.
set -euo pipefail
cd "$(dirname "$0")/../.."
CHART_VERSION=97.3.1
CHART_SHA256=4a263e4d73f1111a6a52ef2c96961f579726e518fec48e93c9472c760a1dce30
REPOSITORY=https://prometheus-community.github.io/helm-charts
NS=monitoring
fail() { echo "FAIL  $*" >&2; exit 1; }

echo "== preconditions (context $(kubectl config current-context))"
command -v helm >/dev/null || fail "helm is not installed"
kubectl get namespace fraud >/dev/null 2>&1 || fail "namespace fraud not found (run: make k8s-data-up)"
# with the default deny and without this rule, every service would be reported down
if kubectl -n fraud get networkpolicy default-deny >/dev/null 2>&1; then
  kubectl -n fraud get networkpolicy services-metrics-ingress >/dev/null 2>&1 \
    || fail "the NetworkPolicies do not let Prometheus through (run: make k8s-netpol-up)"
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
helm pull kube-prometheus-stack --repo "$REPOSITORY" --version "$CHART_VERSION" --destination "$TMP"
CHART="$TMP/kube-prometheus-stack-$CHART_VERSION.tgz"
echo "$CHART_SHA256  $CHART" | sha256sum --check --quiet || fail "the chart is not the expected one"

echo "== namespaces, rights, dashboards"
kubectl apply -f k8s/monitoring/
if ! kubectl -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
  head -c 24 /dev/urandom | base64 | tr -d '\n' >"$TMP/admin-password"
  kubectl -n "$NS" create secret generic grafana-admin --from-literal=admin-user=admin \
    --from-file=admin-password="$TMP/admin-password" >/dev/null
  echo "secret/grafana-admin created"
fi
kubectl -n "$NS" create configmap fraud-dashboards --from-file=monitoring/dashboards/ --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_dashboard=1 part-of=fraud-platform -o yaml | kubectl apply -f -

echo "== chart $CHART_VERSION (several minutes the first time: the images are downloaded)"
helm upgrade --install monitoring "$CHART" --namespace "$NS" \
  --values monitoring/kube-prometheus-stack.values.yaml --wait --timeout 15m >/dev/null
# helm does not wait for the pods that the operator creates
for name in prometheus-monitoring-prometheus alertmanager-monitoring-alertmanager; do
  for _ in $(seq 60); do kubectl -n "$NS" get statefulset "$name" >/dev/null 2>&1 && break; sleep 2; done
  kubectl -n "$NS" rollout status "statefulset/$name" --timeout=600s
done
kubectl -n "$NS" get pods
echo "MONITORING UP (next: make k8s-monitoring-verify)"
