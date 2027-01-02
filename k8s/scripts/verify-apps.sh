#!/usr/bin/env bash
# Verify backend application services deployed in namespace fraud.
# Usage: k8s/scripts/verify-apps.sh [service ...]      (default: audit-service)
# Read-only. Passwords are never printed.
set -uo pipefail

NS=fraud
SERVICES=("$@")
[ "${#SERVICES[@]}" -eq 0 ] && SERVICES=(audit-service)
FAILED=0
PF_PIDS=()
trap 'for p in "${PF_PIDS[@]:-}"; do kill "$p" 2>/dev/null; done' EXIT

ok()   { echo "OK    $*"; }
bad()  { echo "FAIL  $*"; FAILED=1; }

declare -A PORT=( [transaction-service]=8081 [risk-management-service]=8082 [customer-service]=8083
                  [auth-service]=8084 [audit-service]=8085 [notification-service]=8086 [api-gateway]=9090 )
psql_db() { printf '%s\n' "$2" | kubectl -n "$NS" exec -i postgres-0 -- psql -U postgres -d "$1" -At 2>&1; }
psql_audit() { psql_db audit_db "$1"; }

for svc in "${SERVICES[@]}"; do
  echo "== $svc"
  want="$(kubectl -n "$NS" get deploy "$svc" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
  have="$(kubectl -n "$NS" get deploy "$svc" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  [ -n "$want" ] && [ "${have:-0}" = "$want" ] && ok "deployment ready ($have/$want)" || { bad "deployment not ready (${have:-0}/${want:-?})"; continue; }

  uid="$(kubectl -n "$NS" get pod -l "app=$svc" -o jsonpath='{.items[0].spec.securityContext.runAsUser}')"
  want_uid=10001; [ "$svc" = "frontend" ] && want_uid=101
  [ "$uid" = "$want_uid" ] && ok "pod runs as uid $want_uid" || bad "pod runs as uid '$uid' (expected $want_uid)"

  if [ "${want:-1}" -ge 2 ]; then
    nodes="$(kubectl -n "$NS" get pod -l "app=$svc" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | grep -c .)"
    [ "$nodes" -ge 2 ] && ok "replicas run on $nodes nodes" || bad "all replicas are on one node"
    min="$(kubectl -n "$NS" get pdb "$svc" -o jsonpath='{.spec.minAvailable}' 2>/dev/null)"
    [ "$min" = "1" ] && ok "PodDisruptionBudget minAvailable 1" || bad "no PodDisruptionBudget with minAvailable 1"
  fi

  port="${PORT[$svc]:-}"
  if [ -n "$port" ]; then
    lp=$((20000 + RANDOM % 20000))
    kubectl -n "$NS" port-forward "svc/$svc" "$lp:$port" >/dev/null 2>&1 &
    PF_PIDS+=("$!")
    for _ in $(seq 1 20); do curl -fs "http://127.0.0.1:$lp/actuator/health/liveness" >/dev/null 2>&1 && break; sleep 1; done
    live="$(curl -fs "http://127.0.0.1:$lp/actuator/health/liveness" || true)"
    ready="$(curl -fs "http://127.0.0.1:$lp/actuator/health/readiness" || true)"
    prom="$(curl -fs "http://127.0.0.1:$lp/actuator/prometheus" 2>/dev/null || true)"
    grep -q '"status":"UP"' <<<"$live" && ok "liveness UP" || bad "liveness not UP"
    # the gateway has no database: its readiness is the application state only
    scope=" (includes the database)"; [ "$svc" = "api-gateway" ] && scope=""
    grep -q '"status":"UP"' <<<"$ready" && ok "readiness UP$scope" || bad "readiness not UP"
    grep -q '^jvm_memory' <<<"$prom" && ok "prometheus metrics exposed" || echo "INFO  /actuator/prometheus not readable without credentials (check later with Prometheus)"
    if [ "$svc" = "auth-service" ]; then
      # unknown account: proves endpoint + database, changes no failure counter and uses no secret
      code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
        -d '{"email":"verify-probe@example.invalid","password":"not-a-real-password"}' \
        "http://127.0.0.1:$lp/api/v1/auth/login")"
      [ "$code" = "401" ] && ok "login with an unknown account is refused (401)" || bad "login probe returned HTTP $code (expected 401)"
    fi
    if [ "$svc" = "customer-service" ]; then
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$lp/api/v1/customers")"
      [ "$code" = "401" ] && ok "customer list without a token is refused (401)" || bad "unauthenticated list returned HTTP $code (expected 401)"
    fi
    if [ "$svc" = "notification-service" ]; then
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$lp/api/v1/notifications")"
      [ "$code" = "401" ] && ok "notification list without a token is refused (401)" || bad "unauthenticated list returned HTTP $code (expected 401)"
      # no token and an empty alert list: nothing can be written even if the call were accepted
      code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
        -d '{"alerts":[]}' "http://127.0.0.1:$lp/internal/alerts")"
      [ "$code" = "401" ] && ok "alert webhook without its token is refused (401)" || bad "alert webhook returned HTTP $code (expected 401)"
    fi
    if [ "$svc" = "api-gateway" ]; then
      ap=$((20000 + RANDOM % 20000))
      kubectl -n "$NS" port-forward "svc/$svc" "$ap:8080" >/dev/null 2>&1 &
      PF_PIDS+=("$!")
      api="http://127.0.0.1:$ap"
      for _ in $(seq 1 20); do curl -s -o /dev/null "$api/" && break; sleep 1; done
      for path in customers transactions decision-rules audit notifications; do
        code="$(curl -s -o /dev/null -w '%{http_code}' "$api/api/v1/$path")"
        [ "$code" = "401" ] && ok "/api/v1/$path without a token is refused (401)" || bad "/api/v1/$path returned HTTP $code (expected 401)"
      done
      # login is open at the gateway: this 401 comes from auth-service, which proves the route
      code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
        -d '{"email":"verify-probe@example.invalid","password":"not-a-real-password"}' "$api/api/v1/auth/login")"
      [ "$code" = "401" ] && ok "login is routed to auth-service (unknown account: 401)" || bad "routed login returned HTTP $code (expected 401)"
      code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"alerts":[]}' "$api/internal/alerts")"
      [ "$code" = "404" ] && ok "alert webhook is hidden at the gateway (404)" || bad "/internal/alerts returned HTTP $code (expected 404)"
    fi
    if [ "$svc" = "transaction-service" ]; then
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$lp/api/v1/transactions")"
      [ "$code" = "401" ] && ok "transaction list without a token is refused (401)" || bad "unauthenticated list returned HTTP $code (expected 401)"
    fi
    if [ "$svc" = "risk-management-service" ]; then
      code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$lp/api/v1/decision-rules")"
      [ "$code" = "401" ] && ok "decision rules without a token are refused (401)" || bad "unauthenticated rules returned HTTP $code (expected 401)"
      code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:$lp/internal/risk/assess")"
      [ "$code" = "401" ] && ok "assessment without a token is refused (401)" || bad "unauthenticated assessment returned HTTP $code (expected 401)"
    fi
  fi
done

if [[ " ${SERVICES[*]} " == *" audit-service "* ]]; then
  echo "== audit data checks"
  n="$(psql_audit "SELECT count(*) FROM pg_trigger WHERE tgname='audit_immutable' AND NOT tgisinternal;")"
  [ "$n" = "1" ] && ok "trigger audit_immutable present" || bad "trigger audit_immutable: '$n'"
  p="$(psql_audit "SELECT has_table_privilege('audit_app','audit_log','INSERT'), has_table_privilege('audit_app','audit_log','SELECT'), has_table_privilege('audit_app','audit_log','UPDATE'), has_table_privilege('audit_app','audit_log','DELETE');")"
  [ "$p" = "t|t|f|f" ] && ok "audit_app has INSERT+SELECT only on audit_log" || bad "audit_app privileges on audit_log: '$p' (expected t|t|f|f)"
  consumers="$(kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_consumers -p fraud 2>/dev/null || true)"
  c="$(awk '$1=="audit.q"' <<<"$consumers" | wc -l)"
  [ "$c" -ge 1 ] && ok "audit.q has $c consumer(s): svc-audit authenticated on RabbitMQ" || bad "audit.q has no consumer"
fi

if [[ " ${SERVICES[*]} " == *" auth-service "* ]]; then
  echo "== auth data and event checks"
  n="$(psql_db auth_db "SELECT count(*) FROM users WHERE email IN ('system@bank.internal','analyst1@bank.internal','analyst2@bank.internal','admin@bank.internal','transaction-service@service.internal');")"
  [ "$n" = "5" ] && ok "5 bootstrap accounts present" || bad "bootstrap accounts: '$n' (expected 5)"

  # end to end: auth outbox -> fraud.events -> audit.q -> audit-service -> audit_log
  ids="$(psql_db auth_db "SELECT event_id FROM outbox_events WHERE routing_key='user.created';")"
  total="$(grep -cE '^[0-9a-f-]{36}$' <<<"$ids")"
  if [ "$total" -lt 4 ]; then
    bad "user.created events in the auth outbox: $total (expected at least 4)"
  else
    list="$(grep -E '^[0-9a-f-]{36}$' <<<"$ids" | sed "s/.*/'&'/" | paste -sd,)"
    pending=""
    seen=""
    for _ in $(seq 1 20); do
      pending="$(psql_db auth_db "SELECT count(*) FROM outbox_events WHERE published_at IS NULL;")"
      seen="$(psql_audit "SELECT count(*) FROM audit_log WHERE action='USER_CREATED' AND event_id::text IN ($list);")"
      [ "$pending" = "0" ] && [ "$seen" = "$total" ] && break
      sleep 1
    done
    [ "$pending" = "0" ] && ok "auth outbox fully published" || bad "auth outbox still has '$pending' pending event(s)"
    [ "$seen" = "$total" ] && ok "audit_log holds all $total user.created events (end to end)" \
      || bad "audit_log holds '$seen' of $total user.created events"
  fi
fi

if [[ " ${SERVICES[*]} " == *" customer-service "* ]]; then
  echo "== customer data and queue checks"
  n="$(psql_db customer_db "SELECT count(*) FROM flyway_schema_history WHERE success;")"
  [ "$n" = "4" ] && ok "4 Flyway migrations applied" || bad "successful migrations: '$n' (expected 4)"
  n="$(psql_db customer_db "SELECT count(*) FROM outbox_events WHERE published_at IS NULL;")"
  [ "$n" = "0" ] && ok "customer outbox has no pending event" || bad "customer outbox pending: '$n'"

  # a consumer on the queue proves CUSTOMER_PROFILE_CONSUMER_ENABLED and the svc-customer login
  queues="$(kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_queues -p fraud name messages consumers 2>/dev/null)"
  c="$(awk '$1=="customer-profile.q"{print $3}' <<<"$queues")"
  [ "${c:-0}" -ge 1 ] && ok "customer-profile.q has $c consumer(s)" || bad "customer-profile.q has no consumer"
  for q in customer-profile.q customer-profile.q.dlq; do
    m="$(awk -v q="$q" '$1==q{print $2}' <<<"$queues")"
    [ "$m" = "0" ] && ok "$q is empty" || bad "$q holds '$m' message(s)"
  done
fi

if [[ " ${SERVICES[*]} " == *" notification-service "* ]]; then
  echo "== notification data and queue checks"
  n="$(psql_db notification_db "SELECT count(*) FROM flyway_schema_history WHERE success;")"
  [ "$n" = "1" ] && ok "1 Flyway migration applied" || bad "successful migrations: '$n' (expected 1)"

  # a consumer on the queue proves the svc-notification login
  queues="$(kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_queues -p fraud name messages consumers 2>/dev/null)"
  c="$(awk '$1=="notification.q"{print $3}' <<<"$queues")"
  [ "${c:-0}" -ge 1 ] && ok "notification.q has $c consumer(s)" || bad "notification.q has no consumer"
  for q in notification.q notification.q.dlq; do
    m="$(awk -v q="$q" '$1==q{print $2}' <<<"$queues")"
    [ "$m" = "0" ] && ok "$q is empty" || bad "$q holds '$m' message(s)"
  done
fi

if [[ " ${SERVICES[*]} " == *" risk-management-service "* ]]; then
  echo "== risk data checks"
  n="$(psql_db risk_db "SELECT count(*) FROM flyway_schema_history WHERE success;")"
  [ "$n" = "4" ] && ok "4 Flyway migrations applied" || bad "successful migrations: '$n' (expected 4)"
  n="$(psql_db risk_db "SELECT count(*) FROM outbox_events WHERE published_at IS NULL;")"
  [ "$n" = "0" ] && ok "risk outbox has no pending event" || bad "risk outbox pending: '$n'"
  n="$(psql_db risk_db "SELECT count(*) FROM decision_rules WHERE active;")"
  echo "INFO  active decision rules: $n (0 means assessments answer 503 RULES_UNAVAILABLE)"
fi

if [[ " ${SERVICES[*]} " == *" transaction-service "* ]]; then
  echo "== transaction data and queue checks"
  n="$(psql_db transaction_db "SELECT count(*) FROM flyway_schema_history WHERE success;")"
  [ "$n" = "3" ] && ok "3 Flyway migrations applied" || bad "successful migrations: '$n' (expected 3)"
  queues="$(kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_queues -p fraud name messages consumers --no-table-headers 2>/dev/null || true)"
  read -r msgs cons <<<"$(awk '$1=="transaction-review.q" {print $2, $3}' <<<"$queues")"
  [ "${cons:-0}" -ge 1 ] && ok "transaction-review.q has $cons consumer(s)" || bad "no consumer on transaction-review.q"
  [ "${msgs:-x}" = "0" ] && ok "transaction-review.q is empty" || bad "transaction-review.q holds '${msgs:-?}' message(s)"
  dlq="$(awk '$1=="transaction-review.dlq" {print $2}' <<<"$queues")"
  [ "$dlq" = "0" ] && ok "transaction-review.dlq is empty" || bad "transaction-review.dlq holds '${dlq:-?}' message(s)"
fi

if [[ " ${SERVICES[*]} " == *" ml-service "* ]]; then
  echo "== ml-service HTTP checks"
  lp=$((20000 + RANDOM % 20000))
  kubectl -n "$NS" port-forward svc/ml-service "$lp:8000" >/dev/null 2>&1 &
  PF_PIDS+=("$!")
  base="http://127.0.0.1:$lp"
  for _ in $(seq 1 20); do curl -fs "$base/health" >/dev/null 2>&1 && break; sleep 1; done
  grep -q '"status":"UP"' <<<"$(curl -fs "$base/health" || true)" && ok "health UP" || bad "health not UP"
  ready="$(curl -fs "$base/ready" || true)"
  grep -q '"model_version":"synthetic-team-demo-v1"' <<<"$ready" && ok "ready with the team-demo adapter" || bad "not ready with the demo adapter: '$ready'"

  # the three scenarios of the fixture; V1 selects the scenario, scoring writes nothing
  for case in "-1.0 0 0.1 0.05" "1.0 1 0.95 0.05" "0.0 0 0.4 0.75"; do
    read -r v1 pred prob unc <<<"$case"
    body="$(python3 -c 'import json,sys; f={f"V{i}":0.0 for i in range(1,29)}; f["V1"]=float(sys.argv[1]); f["Amount"]=1.0; print(json.dumps({"transaction_id":"verify-probe","features":f}))' "$v1")"
    out="$(curl -fs -H 'Content-Type: application/json' -d "$body" "$base/predict" || true)"
    got="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["prediction"], d["probability"], d["uncertainty"])' "$out" 2>/dev/null || true)"
    [ "$got" = "$pred $prob $unc" ] && ok "predict V1=$v1 -> $got" || bad "predict V1=$v1 returned '$got' (expected $pred $prob $unc)"
  done
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"transaction_id":"verify-probe","features":{"V1":0.0}}' "$base/predict")"
  [ "$code" = "422" ] && ok "incomplete features are refused (422)" || bad "incomplete features returned HTTP $code (expected 422)"
  grep -q '^ml_predictions_total' <<<"$(curl -fs "$base/metrics" || true)" && ok "prometheus metrics exposed on /metrics" || bad "/metrics not readable"

  # the port opened to Prometheus: the metrics, and no scoring
  lp=$((20000 + RANDOM % 20000))
  kubectl -n "$NS" port-forward svc/ml-service "$lp:9100" >/dev/null 2>&1 &
  PF_PIDS+=("$!")
  base="http://127.0.0.1:$lp"
  for _ in $(seq 1 20); do curl -fs "$base/metrics" >/dev/null 2>&1 && break; sleep 1; done
  grep -q '^ml_predictions_total' <<<"$(curl -fs "$base/metrics" || true)" && ok "metrics port serves /metrics" || bad "metrics port: /metrics not readable"
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "$body" "$base/predict")"
  [[ "$code" == 501 ]] && ok "metrics port refuses /predict (501)" || bad "metrics port: /predict returned HTTP $code (expected 501)"
fi

if [[ " ${SERVICES[*]} " == *" simulator-control "* ]]; then
  echo "== simulator-control checks (no run is started, nothing is sent)"
  lp=$((20000 + RANDOM % 20000))
  kubectl -n "$NS" port-forward svc/simulator-control "$lp:8087" >/dev/null 2>&1 &
  PF_PIDS+=("$!")
  base="http://127.0.0.1:$lp"
  for _ in $(seq 1 20); do curl -fs "$base/health" >/dev/null 2>&1 && break; sleep 1; done
  grep -q '"status":"UP"' <<<"$(curl -fs "$base/health" || true)" && ok "health UP" || bad "health not UP"
  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/api/v1/simulator/capabilities")"
  [ "$code" = "401" ] && ok "capabilities without a token are refused (401)" || bad "unauthenticated capabilities returned HTTP $code (expected 401)"
  grep -q '^# TYPE' <<<"$(curl -fs "$base/metrics" || true)" && ok "prometheus metrics exposed on /metrics" || bad "/metrics not readable"
  kubectl -n "$NS" exec deploy/simulator-control -- python -c 'import sys; from simulator.data import Dataset; sys.exit(0 if Dataset("/data").unavailable is None else 1)' >/dev/null 2>&1 \
    && ok "demo dataset loads" || bad "demo dataset missing or invalid"
  kubectl -n "$NS" exec deploy/simulator-control -- python -c 'import os,sys; sys.exit(0 if os.environ.get("SIM_PASSWORD") else 1)' >/dev/null 2>&1 \
    && ok "SYSTEM password is set (not printed)" || bad "SYSTEM password not set"
fi

if [[ " ${SERVICES[*]} " == *" frontend "* ]]; then
  echo "== frontend checks"
  lp=$((20000 + RANDOM % 20000))
  kubectl -n "$NS" port-forward svc/frontend "$lp:8088" >/dev/null 2>&1 &
  PF_PIDS+=("$!")
  base="http://127.0.0.1:$lp"
  for _ in $(seq 1 20); do curl -fs "$base/" >/dev/null 2>&1 && break; sleep 1; done
  grep -qi '<!doctype html' <<<"$(curl -fs "$base/" || true)" && ok "console page served" || bad "console page not served"
  grep -qi '^content-security-policy:' <<<"$(curl -fsI "$base/" || true)" && ok "security headers present" || bad "Content-Security-Policy header missing"
  grep -q '"apiBase"' <<<"$(curl -fs "$base/config.json" || true)" && ok "config.json served" || bad "config.json not served"
  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/some/console/route")"
  [ "$code" = "200" ] && ok "deep links fall back to the console page" || bad "deep link returned HTTP $code (expected 200)"
  code="$(curl -s -o /dev/null -w '%{http_code}' "$base/api/v1/customers")"
  [ "$code" = "401" ] && ok "/api is proxied to the gateway (401 without a token)" || bad "proxied API call returned HTTP $code (expected 401)"
fi

echo
if [ "$FAILED" -eq 0 ]; then echo "RESULT: apps healthy (${SERVICES[*]})"; else echo "RESULT: FAILED"; exit 1; fi
