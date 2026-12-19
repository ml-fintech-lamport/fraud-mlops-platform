#!/usr/bin/env bash
# verify-data-layer.sh - checks of PostgreSQL and RabbitMQ in namespace "fraud".
# Add --persist to also delete postgres-0 and prove that the data survives.
set -uo pipefail
NS=fraud
PERSIST=0; [ "${1:-}" = "--persist" ] && PERSIST=1
FAILED=0
ok()   { printf 'OK    %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; FAILED=1; }
pg()   { kubectl -n "$NS" exec postgres-0 -c postgres -- psql -U postgres -v ON_ERROR_STOP=1 -Atc "$1"; }
rq()   { kubectl -n "$NS" exec rabbitmq-0 -c rabbitmq -- "$@"; }

echo "== workloads"
for s in postgres rabbitmq; do
  r="$(kubectl -n "$NS" get sts "$s" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  [ "${r:-0}" = "1" ] && ok "statefulset/$s ready" || bad "statefulset/$s not ready"
done
unbound="$(kubectl -n "$NS" get pvc -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' | grep -vc '^Bound$' || true)"
[ "${unbound:-0}" = "0" ] && ok "all PVCs Bound" || bad "$unbound PVC not Bound"

echo "== postgres"
dbs="$(pg "select datname from pg_database where not datistemplate order by 1" 2>/dev/null)"
for d in transaction_db risk_db auth_db customer_db audit_db notification_db mlflow; do
  grep -qx "$d" <<<"$dbs" && ok "database $d" || bad "database $d missing"
done
roles="$(pg "select rolname from pg_roles where rolname in ('mlflow','backup_reader') order by 1" 2>/dev/null)"
for r in mlflow backup_reader; do
  grep -qx "$r" <<<"$roles" && ok "role $r" || bad "role $r missing"
done
mc="$(pg 'show max_connections' 2>/dev/null)"
[ "$mc" = "300" ] && ok "max_connections=$mc" || warn "max_connections=$mc (expected 300)"
who="$(kubectl -n "$NS" exec postgres-0 -c postgres -- sh -c 'PGPASSWORD="$MLFLOW_DB_PASSWORD" psql -h 127.0.0.1 -U mlflow -d mlflow -Atc "select current_user"' 2>/dev/null)"
[ "$who" = "mlflow" ] && ok "role mlflow can log in to database mlflow (TCP, password)" || bad "role mlflow cannot log in"

echo "== rabbitmq"
rq rabbitmq-diagnostics -q check_running >/dev/null 2>&1 && ok "broker running" || bad "broker not running"
vh="$(rq rabbitmqctl -q list_vhosts --no-table-headers 2>/dev/null)"
grep -qx fraud <<<"$vh" && ok "vhost fraud" || bad "vhost fraud missing (found: $(tr '\n' ' ' <<<"$vh"))"
ex="$(rq rabbitmqctl -q list_exchanges -p fraud name --no-table-headers 2>/dev/null)"
grep -qx 'fraud.events' <<<"$ex" && ok "exchange fraud.events" || warn "exchange fraud.events not found (compare with the backend definitions)"
echo "-- queues (name, messages)"
rq rabbitmqctl -q list_queues -p fraud name messages --no-table-headers 2>/dev/null | sed 's/^/   /'
echo "-- users (name, tags; no password shown)"
rq rabbitmqctl -q list_users --no-table-headers 2>/dev/null | sed 's/^/   /'
n="$(rq wget -qO- http://127.0.0.1:15692/metrics/per-object 2>/dev/null | grep -c '^rabbitmq_queue_messages_ready' || true)"
[ "${n:-0}" -gt 0 ] && ok "per-object metrics on 15692 ($n queue series)" || warn "no per-queue metrics on 15692"

if [ "$PERSIST" -eq 1 ]; then
  echo "== persistence test"
  pg "create table if not exists _persist_check(t timestamptz default now()); insert into _persist_check default values" >/dev/null
  kubectl -n "$NS" delete pod postgres-0 --wait=true >/dev/null
  sleep 3
  kubectl -n "$NS" wait pod/postgres-0 --for=condition=Ready --timeout=240s >/dev/null
  c="$(pg 'select count(*) from _persist_check' 2>/dev/null)"
  [ "${c:-0}" -ge 1 ] && ok "data survived the pod restart (rows=$c)" || bad "data lost after restart"
  pg "drop table if exists _persist_check" >/dev/null
fi

echo
[ "$FAILED" -eq 0 ] && echo "RESULT: data layer healthy" || echo "RESULT: problems found"
exit "$FAILED"
