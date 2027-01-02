#!/usr/bin/env bash
# Usage: k8s/scripts/netpol-test.sh [--baseline]
# Opens TCP connections from temporary pods and compares with what the policies must allow.
# --baseline, before the policies are applied: every connection must succeed, which proves that a
# later "blocked" comes from the policies and not from a service that does not listen.
# The temporary pods get an allow-all egress policy, so a refusal comes from the target's ingress rule.
# The flows of Prometheus and Alertmanager are tested only if the monitoring namespace exists.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
BASELINE=0
[ "${1:-}" = "--baseline" ] && BASELINE=1
TAG="$(git -C modules/backend rev-parse --short HEAD)"
FAILED=0
# pod:namespace:label key:label value
PODS=("netpol-stranger:$NS:app:netpol-stranger" "netpol-allowed:$NS:app:ha-probe"
  "netpol-false-prometheus:$NS:app.kubernetes.io/name:prometheus")
MONITORING=0
# only a namespace that does not exist may skip these flows, not a refused or failed read
found="$(kubectl get namespace monitoring --ignore-not-found -o name)" || { echo "FAIL  cannot read the namespace monitoring"; exit 1; }
if [[ -n "$found" ]]; then
  MONITORING=1
  PODS+=(netpol-prometheus:monitoring:app.kubernetes.io/name:prometheus
    netpol-alertmanager:monitoring:app.kubernetes.io/name:alertmanager
    netpol-monitoring-stranger:monitoring:app:netpol-stranger)
fi

manifest() {
  cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: netpol-test-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {role: netpol-test}}
  policyTypes: [Egress]
  egress: [{}]
YAML
  local pod name ns key value
  for pod in "${PODS[@]}"; do
    IFS=: read -r name ns key value <<<"$pod"
    cat <<YAML
---
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $ns, labels: {$key: $value, role: netpol-test}}
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 600
  enableServiceLinks: false
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: fraud/ml-service:$TAG
      imagePullPolicy: IfNotPresent
      command: ["sleep", "600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {cpu: 100m, memory: 64Mi}}
YAML
  done
}
trap 'manifest | kubectl delete -f - --ignore-not-found --wait >/dev/null' EXIT

connect() { # pod host port -> "open" or "blocked"
  local ns="$NS"
  [[ " ${PODS[*]} " != *" $1:monitoring:"* ]] || ns=monitoring
  kubectl -n "$ns" exec "$1" -- python -I -c '
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3).close()
    print("open")
except OSError:
    print("blocked")
' "$2.$NS" "$3"
}

expect() { # open|blocked pod host port
  local want="$1" got
  [ "$BASELINE" = 1 ] && want=open
  got="$(connect "$2" "$3" "$4")"
  if [ "$got" = "$want" ]; then echo "OK    $2 -> $3:$4 $got"
  else echo "FAIL  $2 -> $3:$4 $got (expected $want)"; FAILED=1; fi
}

manifest | kubectl apply -f - >/dev/null
for ns in "$NS" monitoring; do
  [[ "$ns" == "$NS" || "$MONITORING" == 1 ]] || continue
  kubectl -n "$ns" wait --for=condition=ready pod -l role=netpol-test --timeout=60s >/dev/null
done
sleep 10 # the policy controller needs a moment to program a new pod

echo "== a pod nobody allows"
for target in api-gateway:8080 api-gateway:9090 auth-service:8084 transaction-service:8081 ml-service:8000 mlflow:5000 postgres:5432 rabbitmq:5672; do
  expect blocked netpol-stranger "${target%:*}" "${target#*:}"
done
echo "== a pod with an allowed label"
expect open netpol-allowed api-gateway 8080
expect open netpol-allowed api-gateway 9090
expect open netpol-allowed ml-service 8000
expect blocked netpol-allowed postgres 5432
echo "== monitoring"
METRICS=(api-gateway:9090 auth-service:8084 customer-service:8083 transaction-service:8081 risk-management-service:8082
  audit-service:8085 notification-service:8086 simulator-control:8087 ml-service:9100 rabbitmq:15692)
# the label alone is not enough, the pod must be in the monitoring namespace
for target in "${METRICS[@]}"; do expect blocked netpol-false-prometheus "${target%:*}" "${target#*:}"; done
if [[ "$MONITORING" == 1 ]]; then
  for target in "${METRICS[@]}"; do
    expect open netpol-prometheus "${target%:*}" "${target#*:}"
    expect blocked netpol-monitoring-stranger "${target%:*}" "${target#*:}"
  done
  for target in api-gateway:8080 ml-service:8000 rabbitmq:5672 rabbitmq:15672 postgres:5432 mlflow:5000; do
    expect blocked netpol-prometheus "${target%:*}" "${target#*:}"
  done
  expect open netpol-alertmanager notification-service 8086
  for target in api-gateway:8080 api-gateway:9090 auth-service:8084 postgres:5432; do
    expect blocked netpol-alertmanager "${target%:*}" "${target#*:}"
  done
else
  echo "SKIP  no monitoring namespace: Prometheus and Alertmanager not tested"
fi
echo "== egress of real workloads (ml-service may only resolve names, the console never reaches management)"
ml="$(kubectl -n "$NS" get pod -l app=ml-service -o jsonpath='{.items[0].metadata.name}')"
expect blocked "$ml" postgres 5432
expect blocked "$ml" api-gateway 8080
front="$(kubectl -n "$NS" get pod -l app=frontend -o jsonpath='{.items[0].metadata.name}')"
if [ "$BASELINE" = 0 ]; then
  if kubectl -n "$NS" exec "$front" -- wget -q -T 3 -O /dev/null http://api-gateway:9090/actuator/health/readiness 2>/dev/null; then
    echo "FAIL  $front -> api-gateway:9090 open (expected blocked)"; FAILED=1
  else echo "OK    $front -> api-gateway:9090 blocked"; fi
  kubectl -n "$NS" exec "$front" -- wget -q -T 5 -O /dev/null http://127.0.0.1:8088/ && echo "OK    frontend serves" || { echo "FAIL  frontend"; FAILED=1; }
fi

if [ "$FAILED" -eq 0 ]; then echo "RESULT: network flows as expected"; else echo "RESULT: FAILED"; exit 1; fi
