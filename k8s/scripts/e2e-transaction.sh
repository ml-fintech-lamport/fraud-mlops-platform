#!/usr/bin/env bash
# Usage: k8s/scripts/e2e-transaction.sh --confirm   (run from the repository root)
# End-to-end test: gateway -> transaction -> risk -> audit, customer profile, notification.
# Needs the decision rules created by e2e-risk.sh; it never creates or changes them.
# WRITES DURABLE DATA (audit_log is append-only). Safe to rerun: fixed identifiers.
set -euo pipefail
[ "${1:-}" = "--confirm" ] || { echo "this test writes durable data: rerun with --confirm"; exit 2; }
cd "$(dirname "$0")/../.."
NS=fraud
TAG="${BACKEND_TAG:-$(git -C modules/backend rev-parse --short HEAD)}"
FAILED=0
sql() { kubectl -n "$NS" exec postgres-0 -- psql -U postgres -d "$1" -At -c "$2"; }
cleanup() { kubectl -n "$NS" delete job/e2e-transaction configmap/e2e-transaction --ignore-not-found --wait >/dev/null; }
# expect <label> <db> <query> <value>: polls for 60s, the flow is asynchronous
expect() {
  local got=""
  for _ in $(seq 1 30); do
    got="$(sql "$2" "$3")"
    [ "$got" = "$4" ] && { echo "OK    $1"; return 0; }
    sleep 2
  done
  echo "FAIL  $1: got '$got', expected '$4'"; FAILED=1
}

# refuse before writing anything if the flow cannot give the expected decisions
rules="$(sql risk_db "SELECT count(*) FROM decision_rules WHERE active AND probability_threshold=0.8 AND uncertainty_threshold=0.25")"
[ "$rules" = "1" ] || { echo "FAIL  expected decision rules are not active (run e2e-risk.sh first)"; exit 1; }
for d in api-gateway transaction-service risk-management-service ml-service; do
  [ "$(kubectl -n "$NS" get deploy "$d" -o jsonpath='{.status.readyReplicas}')" -ge 1 ] 2>/dev/null \
    || { echo "FAIL  $d is not ready"; exit 1; }
done

cleanup
trap cleanup EXIT
kubectl -n "$NS" create configmap e2e-transaction --from-file=k8s/scripts/e2e_transaction.py >/dev/null
sed "s/__BACKEND_TAG__/$TAG/g" k8s/tests/e2e-transaction-job.yaml | kubectl apply -f - >/dev/null
if ! kubectl -n "$NS" wait --for=condition=complete job/e2e-transaction --timeout=200s >/dev/null; then
  kubectl -n "$NS" logs job/e2e-transaction || true
  echo "RESULT: FAILED"; exit 1
fi
kubectl -n "$NS" logs job/e2e-transaction

tx="('e2e-tx-approve','e2e-tx-block','e2e-tx-review')"
expect "transaction statuses" transaction_db "SELECT string_agg(transaction_id||'='||status, ',' ORDER BY transaction_id) FROM transactions WHERE transaction_id IN $tx" "e2e-tx-approve=EVALUATED,e2e-tx-block=EVALUATED,e2e-tx-review=PENDING_REVIEW"
expect "risk stored the 3 decisions" risk_db "SELECT count(*) FROM risk_decisions WHERE transaction_id IN $tx" 3
expect "risk outbox fully published" risk_db "SELECT count(*) FROM outbox_events WHERE published_at IS NULL" 0
expect "audit_log holds the 3 evaluations" audit_db "SELECT count(DISTINCT transaction_id) FROM audit_log WHERE transaction_id IN $tx" 3
cust_event="$(sql customer_db "SELECT event_id FROM outbox_relay_events WHERE routing_key='customer.created' AND payload::text LIKE '%C-900002%' LIMIT 1")"
expect "audit_log holds customer.created" audit_db "SELECT count(*) FROM audit_log WHERE event_id::text='$cust_event'" 1
expect "customer profile counts 3 evaluations, 2 alerts" customer_db "SELECT transaction_count||'/'||alert_count FROM risk_profiles WHERE customer_id='C-900002'" 3/2
expect "notifications for BLOCK and REVIEW" notification_db "SELECT count(*) FROM notifications WHERE transaction_id IN $tx" 2
expect "one open review case" risk_db "SELECT count(*) FROM review_cases WHERE transaction_id='e2e-tx-review' AND status='OPEN'" 1
queues="$(kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_queues -p fraud name messages --no-table-headers)"
dead="$(awk '$1 ~ /\.dlq$/ && $2 > 0' <<<"$queues")"
[ -z "$dead" ] && echo "OK    all dead-letter queues are empty" || { echo "FAIL  dead letters: $dead"; FAILED=1; }

if [ "$FAILED" -eq 0 ]; then echo "RESULT: e2e transaction flow healthy"; else echo "RESULT: FAILED"; exit 1; fi
