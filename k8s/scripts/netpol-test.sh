#!/usr/bin/env bash
# Usage: k8s/scripts/netpol-test.sh [--baseline]
# Opens TCP connections from temporary pods and compares with what the policies must allow.
# --baseline, before the policies are applied: every connection must succeed, which proves that a
# later "blocked" comes from the policies and not from a service that does not listen.
# The temporary pods get an allow-all egress policy, so a refusal comes from the target's ingress rule.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
BASELINE=0
[ "${1:-}" = "--baseline" ] && BASELINE=1
TAG="$(git -C modules/backend rev-parse --short HEAD)"
FAILED=0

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
  local name app
  for name in netpol-stranger:netpol-stranger netpol-allowed:ha-probe; do
    app="${name#*:}"; name="${name%:*}"
    cat <<YAML
---
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $NS, labels: {app: $app, role: netpol-test}}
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
  kubectl -n "$NS" exec "$1" -- python -I -c '
import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3).close()
    print("open")
except OSError:
    print("blocked")
' "$2" "$3"
}

expect() { # open|blocked pod host port
  local want="$1" got
  [ "$BASELINE" = 1 ] && want=open
  got="$(connect "$2" "$3" "$4")"
  if [ "$got" = "$want" ]; then echo "OK    $2 -> $3:$4 $got"
  else echo "FAIL  $2 -> $3:$4 $got (expected $want)"; FAILED=1; fi
}

manifest | kubectl apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=ready pod/netpol-stranger pod/netpol-allowed --timeout=60s >/dev/null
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
