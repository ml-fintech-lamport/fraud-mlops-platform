#!/usr/bin/env bash
# Puts a backup back in the databases of a cluster. Procedure, limits and undo: docs/restore.md
#
# Usage: k8s/scripts/restore-backup.sh --list    CONTEXT
#        k8s/scripts/restore-backup.sh --check   CONTEXT <stamp | ->
#        k8s/scripts/restore-backup.sh --confirm CONTEXT <stamp | -> [--new-secrets]
#        k8s/scripts/restore-backup.sh --undo    CONTEXT <restore id>
#
#   CONTEXT        kubectl context, always written out: the current one is never used
#   <stamp>        a backup of the pg-backups volume of that cluster
#   -              an archive on standard input: gpg --decrypt <stamp>.tar.gpg | restore-backup.sh ... -
#   --check        reads the backup and compares it with its checksums, changes nothing
#   --new-secrets  the Secrets are not the ones of the time of the backup (rebuilt machine): see below
#
# --confirm and --undo STOP every service of the namespace, and start them again at the end. Both ask you to type
# the name of the context first. Nothing is deleted: the current databases are renamed
# <name>_before_<restore id>, and --undo puts them back. If the script was killed, --undo repairs: docs/restore.md
#
# The backup holds the password hashes of the accounts, and auth-service never changes an existing account.
# After a rebuild with new Secrets nobody could log in, transaction-service included. --new-secrets copies the
# hashes of the accounts that the new platform created, from the databases it created, into the restored ones.
set -euo pipefail
NS=fraud
DATABASES="auth_db customer_db transaction_db risk_db audit_db notification_db mlflow"
STAGE=/tmp/restore # in the postgres pod
REPLICAS=fraud-platform/replicas-before-restore

usage() { sed -n '4,7s/^# \{0,1\}//p' "$0" >&2; exit 2; }
fail() { echo "FAIL  $*" >&2; exit 1; }
ok() { echo "OK    $*"; }

MODE="${1:-}" CONTEXT="${2:-}" SOURCE="${3:-}" NEW_SECRETS=0
case "$MODE" in
  --list) [[ $# -eq 2 ]] || usage ;;
  --check | --undo) [[ $# -eq 3 ]] || usage ;;
  --confirm)
    [[ $# -eq 3 || ($# -eq 4 && "$4" == --new-secrets) ]] || usage
    [[ $# -eq 3 ]] || NEW_SECRETS=1 ;;
  *) usage ;;
esac
[[ -n "$CONTEXT" ]] || usage
case "$MODE" in
  --undo) [[ "$SOURCE" =~ ^[0-9]{14}$ ]] || fail "not a restore id: $SOURCE" ;;
  --check | --confirm) [[ "$SOURCE" == - || "$SOURCE" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || fail "not a backup name: $SOURCE" ;;
esac

k() { kubectl --context "$CONTEXT" -n "$NS" "$@"; }
pod() { k exec -i postgres-0 -c postgres -- "$@"; }
# </dev/null: psql must not swallow the input of the loops that call it
sql() { pod psql -U postgres -AtXq -v ON_ERROR_STOP=1 -d "$1" -c "$2" </dev/null; }

k get statefulset postgres >/dev/null || fail "no PostgreSQL in namespace $NS of context $CONTEXT"
k wait pod/postgres-0 --for=condition=Ready --timeout=60s >/dev/null || fail "postgres-0 is not ready"

# The node and the folder of the pg-backups volume. The backups are read there: no pod has to mount them.
locate() {
  local volume
  volume="$(k get pvc pg-backups -o jsonpath='{.spec.volumeName}')" || fail "no pg-backups volume"
  folder="$(k get pv "$volume" -o jsonpath='{.spec.local.path}{.spec.hostPath.path}')"
  node="$(k get pv "$volume" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')"
  [[ -n "$folder" && -n "$node" ]] || fail "cannot locate the pg-backups volume"
}

if [[ "$MODE" == --list ]]; then
  locate
  docker exec "$node" ls "$folder" | grep -E '^[0-9]{8}T[0-9]{6}Z$' | sort
  exit 0
fi

stop_services() {
  local name replicas
  k patch cronjob pg-backup -p '{"spec":{"suspend":true}}' >/dev/null
  while read -r name replicas; do
    # a second run must not record the zeros of the first one
    [[ -n "$(k get deployment "$name" -o jsonpath="{.metadata.annotations.${REPLICAS//./\\.}}")" ]] \
      || k annotate deployment "$name" "$REPLICAS=$replicas" >/dev/null
    k scale deployment "$name" --replicas=0 >/dev/null
  done < <(k get deployment -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.replicas}{"\n"}{end}')
  for _ in $(seq 1 60); do
    [[ -n "$(k get deployment -o jsonpath='{range .items[*]}{.status.replicas}{end}')" ]] || { ok "services stopped"; return 0; }
    sleep 2
  done
  fail "services still running after 2 minutes"
}

start_services() { # [name]: this one only
  local name replicas list
  list="$(k get deployment -o jsonpath="{range .items[*]}{.metadata.name}{\" \"}{.metadata.annotations.${REPLICAS//./\\.}}{\"\n\"}{end}" \
    | awk -v only="${1:-}" 'NF == 2 && (only == "" || $1 == only)')"
  # all at once, as when the cluster starts, then wait for each
  while read -r name replicas; do
    [[ -z "$name" ]] || k scale deployment "$name" --replicas="$replicas" >/dev/null
  done <<<"$list"
  # before the wait: a service that does not start must not leave the backups suspended
  [[ $# -gt 0 ]] || k patch cronjob pg-backup -p '{"spec":{"suspend":false}}' >/dev/null
  while read -r name replicas; do
    [[ -n "$name" ]] || continue
    k rollout status deployment "$name" --timeout=300s </dev/null >/dev/null || fail "$name does not start"
    k annotate deployment "$name" "$REPLICAS-" >/dev/null
    ok "$name started ($replicas)"
  done <<<"$list"
}

# On the terminal itself: the standard input may be the archive.
ask() { # what will happen
  local answer=""
  { exec 3<>/dev/tty; } 2>/dev/null || fail "no terminal to confirm on: nothing changed"
  printf '%s\nAll the services of %s will stop. Type the name of the context to continue: ' "$1" "$CONTEXT" >&3
  read -r answer <&3 || true
  exec 3>&-
  [[ "$answer" == "$CONTEXT" ]] || fail "cancelled, nothing changed"
}
cleanup() { pod rm -rf "$STAGE" </dev/null >/dev/null 2>&1 || true; }

exists() { [[ "$(sql postgres "select 1 from pg_database where datname = '$1'")" == 1 ]]; }
rename() { # from to
  sql postgres "select pg_terminate_backend(pid) from pg_stat_activity where datname = '$1'" >/dev/null
  sql postgres "alter database \"$1\" rename to \"$2\"" || fail "cannot rename $1 to $2"
}

# Puts the databases set aside by a restore back in place. What the restore had written is kept too.
undo() { # restore id
  local db
  for db in $DATABASES; do
    exists "${db}_before_$1" || { echo "NOTE  $db had no previous version: left as it is"; continue; }
    ! exists "$db" || rename "$db" "${db}_undone_$1"
    rename "${db}_before_$1" "$db"
    ok "$db is the one of before"
  done
}

if [[ "$MODE" == --undo ]]; then
  found=0
  for db in $DATABASES; do ! exists "${db}_before_$SOURCE" || found=1; done
  if [[ "$found" -eq 0 ]]; then
    # killed while it was stopping the services: no database has moved
    [[ -n "$(k get deployment -o jsonpath="{range .items[*]}{.metadata.annotations.${REPLICAS//./\\.}}{end}")" ]] \
      || fail "no database of before restore $SOURCE"
    ask "No database was set aside by restore $SOURCE: only the services have to start again."
    start_services
    cleanup
    echo "RESULT: no database had changed, services started"
    exit 0
  fi
  ask "The databases of before restore $SOURCE come back."
  CHANGED=0
  # shellcheck disable=SC2329 # called by the trap
  undo_exit() {
    local code=$?
    [[ "$code" -ne 0 ]] || return 0
    if [[ "$CHANGED" -eq 0 ]]; then
      echo "== failed before any change: starting the services again" >&2
      (start_services) || echo "FAIL  act by hand: some services are still stopped" >&2
    else
      echo "FAIL  stopped halfway, the services are stopped: run the same command again" >&2
    fi
  }
  trap undo_exit EXIT
  trap 'exit 130' INT TERM
  stop_services
  CHANGED=1
  undo "$SOURCE"
  start_services
  cleanup # left behind if the restore was killed
  echo "RESULT: restore $SOURCE undone"
  exit 0
fi

# --- read the backup into the postgres pod and check it
pod sh -c "rm -rf $STAGE && mkdir -m 700 $STAGE" </dev/null # the archive may be on the standard input
trap cleanup EXIT
if [[ "$SOURCE" == - ]]; then
  pod tar -xf - -C "$STAGE" || fail "cannot read the archive"
else
  locate
  docker exec "$node" test -d "$folder/$SOURCE" || fail "no backup $SOURCE (see --list)"
  docker exec "$node" tar -C "$folder" -cf - "$SOURCE" | pod tar -xf - -C "$STAGE" || fail "cannot copy $SOURCE"
fi
stamp="$(pod ls "$STAGE" </dev/null)"
[[ "$stamp" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || fail "the archive does not hold exactly one backup"
B="$STAGE/$stamp"
pod sh -c "cd $B && sha256sum -c SHA256SUMS >/dev/null 2>&1" </dev/null || fail "$stamp: checksum mismatch"
# shellcheck disable=SC2086 # one word per database
[[ "$(pod cut -d' ' -f1 "$B/tables.txt" </dev/null | sort)" == "$(printf '%s\n' $DATABASES | sort)" ]] \
  || fail "$stamp does not hold the expected databases"
ok "backup $stamp is complete (checksums, 7 databases)"
if [[ "$MODE" == --check ]]; then echo "RESULT: $stamp can be restored, nothing changed"; exit 0; fi

# --- restore
[[ -z "$(k get job -l app=pg-backup -o jsonpath='{range .items[*]}{.status.active}{end}')" ]] || fail "a backup is running"
if [[ "$NEW_SECRETS" -eq 1 ]]; then
  [[ "$(sql auth_db "select count(*) > 0 from users")" == t ]] \
    || fail "--new-secrets needs the accounts that auth-service creates at its first start"
fi
ask "Backup $stamp replaces the seven databases."
id="$(date -u +%Y%m%d%H%M%S)"
echo "== restore $id of backup $stamp in context $CONTEXT"

# Set before the services are stopped: whatever fails from here, they start again and the backups resume.
CHANGED=0
on_exit() {
  local code=$?
  if [[ "$code" -ne 0 && "$CHANGED" -eq 1 ]]; then
    echo "== failed: putting the previous databases back" >&2
    (stop_services) || true # some may have started again
    (undo "$id" && start_services) \
      || echo "FAIL  act by hand: the previous databases are called *_before_$id" >&2
  elif [[ "$code" -ne 0 ]]; then
    echo "== failed before any change: starting the services again" >&2
    (start_services) || echo "FAIL  act by hand: some services are still stopped" >&2
  fi
  cleanup
}
trap on_exit EXIT
trap 'exit 130' INT TERM

stop_services
CHANGED=1
for db in $DATABASES; do ! exists "$db" || rename "$db" "${db}_before_$id"; done
ok "current databases set aside (*_before_$id)"

# The roles exist already on a running platform. Their passwords are not in the backup: they come from the
# Secrets, which the postgres container has in its environment. \getenv keeps them out of any command line.
errors="$(pod psql -U postgres -AtXq -d postgres -f "$B/globals.sql" </dev/null 2>&1 | grep ERROR | grep -v 'already exists' || true)"
[[ -z "$errors" ]] || fail "roles: $errors"
for pair in auth_app:AUTH_DB customer_app:CUSTOMER_DB transaction_app:TRANSACTION_DB risk_app:RISK_DB \
  audit_owner:AUDIT_OWNER audit_app:AUDIT_DB notification_app:NOTIFICATION_DB backup_reader:BACKUP_DB mlflow:MLFLOW_DB; do
  printf '\\getenv pw %s_PASSWORD\nALTER ROLE %s PASSWORD :%spw%s;\n' "${pair#*:}" "${pair%%:*}" "'" "'" \
    | pod psql -U postgres -AtXq -v ON_ERROR_STOP=1 -d postgres >/dev/null || fail "password of ${pair%%:*}"
done
ok "roles and their passwords (from the Secrets)"

while read -r db expected; do
  pod pg_restore -U postgres -d postgres --create --exit-on-error "$B/$db.dump" </dev/null || fail "$db not restored"
  got="$(sql "$db" "select count(*) from pg_tables where schemaname = 'public'")"
  [[ "$got" == "$expected" ]] || fail "$db has $got tables, the backup had $expected"
  ok "$db ($got tables)"
done < <(pod cat "$B/tables.txt" </dev/null)

# rows counted around the dump: the restored number lies between the two
while read -r db table before after; do
  got="$(sql "$db" "select count(*) from public.\"$table\"")"
  [[ "$got" -ge "$before" && "$got" -le "$after" ]] || fail "$db.$table has $got rows, expected $before to $after"
done < <(pod sh -c "paste -d' ' $B/rows.before $B/rows.after" </dev/null \
  | awk '$1 == $4 && $2 == $5 {if ($3 <= $6) print $1, $2, $3, $6; else print $1, $2, $6, $3}')
ok "rows of audit_db and risk_db"
[[ "$(sql audit_db "select tgenabled from pg_trigger where tgname = 'audit_immutable'")" == O ]] \
  || fail "the audit log is not append-only any more"
ok "audit log still append-only"

# Accounts of the platform: same address or name in both databases, hash of the one of before.
copy_hashes() { # database key-column condition
  local query="copy (select $2, password_hash from users where $3) to stdout"
  sql "$1_before_$id" "$query" \
    | pod sh -c "cat >$STAGE/hashes && psql -U postgres -AtXq -v ON_ERROR_STOP=1 -d $1 \
      -c 'create temp table h (k text, v text)' -c '\\copy h from $STAGE/hashes' \
      -c 'update users set password_hash = h.v from h where users.$2 = h.k returning 1' && rm $STAGE/hashes" \
    | grep -c 1
}
if [[ "$NEW_SECRETS" -eq 1 ]]; then
  n="$(copy_hashes auth_db email true)" || fail "accounts of auth_db not updated"
  ok "$n account(s) of auth_db use the new Secrets"
  n="$(copy_hashes mlflow username "username = 'admin'")" || fail "MLflow administrator not updated"
  ok "MLflow administrator uses the new Secrets"
fi

# The files are added to the volume; nothing in it is removed. Not extracted in place: tar would try to
# change the mode of the root of the volume, which does not belong to the user of the pod.
start_services mlflow
count="$(pod cat "$B/artifacts.count" </dev/null)"
pod cat "$B/mlartifacts.tar.gz" </dev/null \
  | k exec -i deploy/mlflow -- sh -c 'd="$(mktemp -d)" && tar -xzf - -C "$d" && cp -R "$d/." /mlartifacts/ && rm -rf "$d"' \
  || fail "MLflow artifacts"
got="$(k exec deploy/mlflow -- sh -c 'find /mlartifacts -type f | wc -l' </dev/null)"
[[ "$got" -ge "$count" ]] || fail "$got MLflow files, the backup had $count"
ok "MLflow artifacts ($count files in the backup, $got in the volume)"

# A backend newer than the backup migrates the restored databases when it starts, audit-service excepted.
start_services
CHANGED=0
echo "RESULT: backup $stamp restored ($id)"
echo "NEXT  check the platform (docs/restore.md). To go back: $0 --undo $CONTEXT $id"
