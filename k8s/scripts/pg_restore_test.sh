#!/bin/sh
# Restores the latest backup into a throwaway PostgreSQL started inside this pod, then checks it.
# The running database is never contacted. POSIX sh (alpine image), run as the postgres user.
# Environment: *_PASSWORD from the Secrets; BACKUP_DIR and WORK_DIR are optional.
set -eu
umask 077
BACKUP_DIR="${BACKUP_DIR:-/backups}"
WORK_DIR="${WORK_DIR:-/work}"
PORT=5499
failed=0
ok()  { echo "OK    $*"; }
bad() { echo "FAIL  $*"; failed=1; }

latest="$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '????????T??????Z' 2>/dev/null | sort | tail -n 1)"
[ -n "$latest" ] || { echo "FAIL  no backup in $BACKUP_DIR"; exit 1; }
echo "== restoring $(basename "$latest")"
(cd "$latest" && sha256sum -c SHA256SUMS >/dev/null) && ok "checksums match" || { echo "FAIL  checksum mismatch"; exit 1; }

initdb -D "$WORK_DIR/data" -U postgres --auth-local=trust --auth-host=scram-sha-256 >/dev/null
pg_ctl -D "$WORK_DIR/data" -w -l "$WORK_DIR/server.log" \
  -o "-p $PORT -k $WORK_DIR -c listen_addresses=127.0.0.1" start >/dev/null
trap 'pg_ctl -D "$WORK_DIR/data" -m immediate stop >/dev/null' EXIT
admin() { psql -h "$WORK_DIR" -p "$PORT" -U postgres -AtX "$@"; }

errors="$(admin -d postgres -f "$latest/globals.sql" 2>&1 >/dev/null | grep ERROR | grep -v 'role "postgres" already exists' || true)"
[ -z "$errors" ] && ok "roles restored" || bad "roles: $errors"

while read -r db expected; do
  pg_restore -h "$WORK_DIR" -p "$PORT" -U postgres -d postgres --create --exit-on-error "$latest/$db.dump"
  got="$(admin -d "$db" -c "select count(*) from pg_tables where schemaname = 'public'")"
  [ "$got" = "$expected" ] && ok "$db restored ($got tables)" || bad "$db has $got tables, backup had $expected"
done <"$latest/tables.txt"

# rows per table: the restored count must lie between the counts taken around the dump
while read -r db table before; do
  after="$(awk -v d="$db" -v t="$table" '$1 == d && $2 == t {print $3}' "$latest/rows.after")"
  got="$(admin -d "$db" -c "select count(*) from public.\"$table\"" </dev/null)"
  low="$before"; high="$after"
  [ "$low" -le "$high" ] || { low="$after"; high="$before"; }
  line="$db.$table: source $before before the dump, $after after; restored $got"
  [ "$got" -ge "$low" ] && [ "$got" -le "$high" ] && ok "$line" || bad "$line"
done <"$latest/rows.before"

# the dump carries no password: set them again from the Secrets, then log in over TCP with each one
for pair in auth_app:AUTH_DB_PASSWORD:auth_db customer_app:CUSTOMER_DB_PASSWORD:customer_db \
  transaction_app:TRANSACTION_DB_PASSWORD:transaction_db risk_app:RISK_DB_PASSWORD:risk_db \
  audit_owner:AUDIT_OWNER_PASSWORD:audit_db audit_app:AUDIT_DB_PASSWORD:audit_db \
  notification_app:NOTIFICATION_DB_PASSWORD:notification_db backup_reader:BACKUP_DB_PASSWORD:audit_db \
  mlflow:MLFLOW_DB_PASSWORD:mlflow; do
  role="${pair%%:*}"; rest="${pair#*:}"; var="${rest%%:*}"; db="${rest#*:}"
  # \getenv keeps the value out of the command line and of the output
  printf '\\getenv pw %s\nALTER ROLE %s PASSWORD :%spw%s;\n' "$var" "$role" "'" "'" | admin -d postgres -v ON_ERROR_STOP=1 -q
  pw=""
  eval "pw=\${$var}"
  who="$(PGPASSWORD="$pw" psql -h 127.0.0.1 -p "$PORT" -U "$role" -d "$db" -AtXc 'select current_user' 2>/dev/null || true)"
  [ "$who" = "$role" ] && ok "$role logs in to $db with its Secret password" || bad "$role cannot log in to $db"
done
PGPASSWORD=not-the-password psql -h 127.0.0.1 -p "$PORT" -U audit_app -d audit_db -AtXc 'select 1' >/dev/null 2>&1 \
  && bad "a wrong password is accepted" || ok "a wrong password is refused"

as_audit() { PGPASSWORD="$AUDIT_DB_PASSWORD" psql -h 127.0.0.1 -p "$PORT" -U audit_app -d audit_db -AtXq -v ON_ERROR_STOP=1 "$@"; }
rows="$(as_audit -c 'select count(*) from audit_log')" && ok "audit_app reads audit_log ($rows rows)" || bad "audit_app cannot read"
as_audit >/dev/null <<'SQL' && ok "audit_app inserts (rolled back)" || bad "audit_app cannot insert"
BEGIN;
INSERT INTO audit_log (event_id, occurred_at, actor_type, actor, action, details_json)
VALUES (gen_random_uuid(), now(), 'SERVICE', 'restore-test', 'CUSTOMER_CREATED', '{}');
ROLLBACK;
SQL
as_audit -c "update audit_log set actor = actor" >/dev/null 2>&1 && bad "audit_app can update" || ok "audit_app cannot update"
trigger="$(admin -d audit_db -c "select tgenabled from pg_trigger where tgname = 'audit_immutable'")"
[ "$trigger" = "O" ] && ok "trigger audit_immutable is present and enabled" || bad "trigger audit_immutable missing"
message="$(admin -d audit_db -c 'delete from audit_log where false' 2>&1 || true)"
echo "$message" | grep -q 'append-only' && ok "even the superuser cannot delete" || bad "delete was not rejected by the trigger"

mkdir "$WORK_DIR/artifacts"
tar -xzf "$latest/mlartifacts.tar.gz" -C "$WORK_DIR/artifacts"
files="$(find "$WORK_DIR/artifacts" -type f | wc -l | tr -d ' ')"
[ "$files" = "$(cat "$latest/artifacts.count")" ] && ok "$files MLflow artifact files extracted" || bad "artifact count differs"

if [ "$failed" -eq 0 ]; then echo "RESULT: backup $(basename "$latest") restores"; else echo "RESULT: FAILED"; exit 1; fi
