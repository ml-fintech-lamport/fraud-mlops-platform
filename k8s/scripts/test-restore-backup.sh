#!/usr/bin/env bash
# Usage: k8s/scripts/test-restore-backup.sh
# Offline tests of restore-backup.sh: its arguments, its confirmation, and what it leaves behind when a step
# fails. Fake kubectl keeps the state of an invented platform in files; the real restore is proven on a
# throwaway cluster (docs/restore.md). Reaches no cluster. Needs script (util-linux) to have a terminal.
# the conditions given to eval are single-quoted on purpose, and they read RC
# shellcheck disable=SC2016,SC2034
set -euo pipefail
RESTORE="${RESTORE:-$(cd "$(dirname "$0")" && pwd)/restore-backup.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK:?}"' EXIT
FAILED=0
CTX=fake-context
STAMP=20270101T020000Z
ID=20270101030405
DATABASES="auth_db customer_db transaction_db risk_db audit_db notification_db mlflow"
export DATABASES

mkdir -p "$WORK/bin"
# replicas/<service>, note/<service> (the annotation), dbs/<database>, suspend: the whole state
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == "--context fake-context -n fraud" ]] || { echo "unknown context: $2" >&2; exit 1; }
shift 4
all="$*"
case "$1 $2" in
  "get statefulset" | "wait pod/postgres-0") ;;
  "get pvc") echo pv-1 ;;
  "get pv") [[ "$all" == *nodeAffinity* ]] && echo node-1 || echo "$FAKE/volume" ;;
  "get job") ;;
  "patch cronjob")
    [[ "$all" == *true* ]] && echo true >"$FAKE/suspend" || echo false >"$FAKE/suspend" ;;
  "get deployment")
    case "$all" in
      *spec.replicas*) for f in "$FAKE"/replicas/*; do echo "${f##*/} $(<"$f")"; done ;;
      *status.replicas*) cat "$FAKE"/replicas/* | grep -v '^0$' || [[ -z "${NEVER_STOPS:-}" ]] || echo 1 ;;
      *metadata.name*) for f in "$FAKE"/replicas/*; do echo "${f##*/} $(cat "$FAKE/note/${f##*/}" 2>/dev/null)"; done ;;
      *range*) cat "$FAKE"/note/* 2>/dev/null ;;
      *) cat "$FAKE/note/$3" 2>/dev/null ;;
    esac
    true ;;
  "annotate deployment") [[ "$4" == *- ]] && rm -f "$FAKE/note/$3" || echo "${4#*=}" >"$FAKE/note/$3" ;;
  "scale deployment")
    echo "scale $3 $4" >>"$FAKE/calls"
    [[ "$3 $4" != "${SCALE_FAILS:-none} --replicas=0" ]] || { echo "scale refused" >&2; exit 1; }
    [[ "$3 $4" != "${KILLED_AT:-none} --replicas=0" ]] || kill -9 "$PPID"
    echo "${4#*=}" >"$FAKE/replicas/$3" ;;
  "rollout status") [[ "$4" != "${NEVER_STARTS:-none}" ]] ;;
  "exec -i")
    while [[ "$1" != -- ]]; do [[ "$1" != deploy/mlflow ]] || mlflow=1; shift; done; shift
    if [[ -n "${mlflow:-}" ]]; then cat >/dev/null; exit 0; fi
    exec "${@//\/tmp\/restore/$FAKE/stage}" ;;
  "exec deploy/mlflow") echo 1 ;;
  *) echo "fake kubectl: $all" >&2; exit 1 ;;
esac
FAKE
cat >"$WORK/bin/psql" <<'FAKE'
#!/usr/bin/env bash
query="${!#}"
case "$query" in
  "select 1 from pg_database"*) name="${query#*\'}"; [[ ! -e "$FAKE/dbs/${name%\'}" ]] || echo 1 ;;
  "alter database"*) IFS='"' read -r _ from _ to _ <<<"$query"; mv "$FAKE/dbs/$from" "$FAKE/dbs/$to" ;;
  *tgenabled*) echo O ;;
  *"count(*)"*) echo 1 ;;
  *) [[ -t 0 ]] || cat >/dev/null ;;
esac
FAKE
cat >"$WORK/bin/pg_restore" <<'FAKE'
#!/usr/bin/env bash
name="$(basename "${!#}" .dump)"
echo restored >"$FAKE/dbs/$name"
[[ "$name" != "${RESTORE_FAILS:-none}" ]]
FAKE
cat >"$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
[[ "$1 $2" == "exec node-1" ]] || exit 1
shift 2; exec "$@"
FAKE
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/sleep"
chmod +x "$WORK"/bin/*

setup() { # name
  export FAKE="$WORK/$1"
  local b="$FAKE/volume/$STAMP" db
  mkdir -p "$FAKE/replicas" "$FAKE/note" "$FAKE/dbs" "$b"
  : >"$FAKE/calls"
  echo false >"$FAKE/suspend"
  for s in api-gateway auth-service frontend; do echo 2 >"$FAKE/replicas/$s"; done
  echo 1 >"$FAKE/replicas/mlflow"
  for db in $DATABASES; do echo current >"$FAKE/dbs/$db"; echo dump >"$b/$db.dump"; echo "$db 1"; done >"$b/tables.txt"
  echo "audit_db audit_log 1" | tee "$b/rows.before" >"$b/rows.after"
  echo 1 >"$b/artifacts.count"; echo roles >"$b/globals.sql"; echo files >"$b/mlartifacts.tar.gz"
  (cd "$b" && sha256sum -- * >SHA256SUMS)
}
run() { OUT="$(PATH="$WORK/bin:$PATH" setsid -w "$RESTORE" "$@" 2>&1 </dev/null)" && RC=0 || RC=$?; } # no terminal
answer() { # text typed on the terminal, arguments
  local typed="$1"; shift
  OUT="$(printf '%s\n' "$typed" | PATH="$WORK/bin:$PATH" script -qec "$(printf '%q ' "$RESTORE" "$@")" /dev/null 2>&1)" && RC=0 || RC=$?
}
check() { # label condition...
  local label="$1"; shift
  if "$@"; then echo "OK    $label"; else echo "FAIL  $label (exit $RC)"; echo "$OUT"; cat "$FAKE"/suspend; FAILED=1; fi
}
said() { grep -q -- "$1" <<<"$OUT"; }
running() { # every service has its replicas, the backups are active, no mark is left
  [[ "$(cat "$FAKE"/replicas/* | tr -d '\n') $(<"$FAKE/suspend") $(find "$FAKE/note" -type f | wc -l)" == "2221 false 0" ]]
}
databases() { # content: all seven have it
  local db
  for db in $DATABASES; do [[ "$(cat "$FAKE/dbs/$db" 2>/dev/null)" == "$1" ]] || return 1; done
}
aside() { find "$FAKE/dbs" -name '*_before_*' | wc -l; }
untouched() { running && databases current && [[ "$(aside)" -eq 0 && ! -s "$FAKE/calls" ]]; }

# --- arguments: refused before anything is read or changed
setup arguments
refused() { # label, exit code, arguments
  local label="$1" code="$2"; shift 2
  run "$@"
  check "refused: $label" eval '[[ $RC -eq '"$code"' ]] && untouched'
}
refused "no argument" 2
refused "unknown option" 2 --force "$CTX" "$STAMP"
refused "no context" 2 --confirm
refused "empty context" 2 --confirm "" "$STAMP"
refused "no backup" 2 --confirm "$CTX"
refused "one argument too many" 2 --check "$CTX" "$STAMP" --new-secrets
refused "unknown option after the backup" 2 --confirm "$CTX" "$STAMP" --now
refused "backup name with a path" 1 --confirm "$CTX" "../$STAMP"
refused "backup name with a command" 1 --confirm "$CTX" "$STAMP;touch $WORK/injected"
refused "restore id with SQL" 1 --undo "$CTX" "$ID'; drop database auth_db; --"
refused "restore id too short" 1 --undo "$CTX" 2027
refused "unknown restore id" 1 --undo "$CTX" "$ID"
refused "unknown backup" 1 --confirm "$CTX" 20200101T000000Z
refused "unknown context" 1 --confirm other-context "$STAMP"
check "no command was run from an argument" [ ! -e "$WORK/injected" ]
run --check "$CTX" "$STAMP"
check "--check: reads, changes nothing" eval 'said "can be restored" && [[ $RC -eq 0 ]] && untouched'

# --- confirmation
run --confirm "$CTX" "$STAMP"
check "no terminal: refused" eval 'said "no terminal" && [[ $RC -eq 1 ]] && untouched'
answer "" --confirm "$CTX" "$STAMP"
check "empty answer: cancelled" eval 'said cancelled && [[ $RC -eq 1 ]] && untouched'
answer yes --confirm "$CTX" "$STAMP"
check "'yes' is not enough: cancelled" eval 'said cancelled && [[ $RC -eq 1 ]] && untouched'

setup good; answer "$CTX" --confirm "$CTX" "$STAMP"
check "name of the context: restored, services started" eval \
  'said "RESULT: backup $STAMP restored" && [[ $RC -eq 0 && $(aside) -eq 7 ]] && databases restored && running'
id="$(sed -n 's/.*== restore \([0-9]*\) of.*/\1/p' <<<"$OUT")"
answer no --undo "$CTX" "$id"
check "--undo asks too: cancelled" eval 'said cancelled && databases restored && running'
answer "$CTX" --undo "$CTX" "$id"
check "--undo: previous databases back" eval '[[ $RC -eq 0 && $(aside) -eq 0 ]] && databases current && running'

# --- a step fails
export SCALE_FAILS=frontend
setup stop; answer "$CTX" --confirm "$CTX" "$STAMP"
check "a service cannot be stopped: the others start again, backups active" eval \
  '[[ $RC -eq 1 && $(aside) -eq 0 ]] && databases current && running'
unset SCALE_FAILS
export NEVER_STOPS=1
setup slow; answer "$CTX" --confirm "$CTX" "$STAMP"
check "the services never finish to stop: they start again, backups active" eval \
  'said "still running" && [[ $RC -eq 1 && $(aside) -eq 0 ]] && databases current && running'
unset NEVER_STOPS
export RESTORE_FAILS=risk_db
setup broken; answer "$CTX" --confirm "$CTX" "$STAMP"
check "a dump cannot be restored: previous databases back" eval \
  '[[ $RC -eq 1 && $(aside) -eq 0 ]] && databases current && running'
unset RESTORE_FAILS
export NEVER_STARTS=auth-service
setup start; answer "$CTX" --confirm "$CTX" "$STAMP"
check "a service does not start: previous databases back, backups active" eval \
  '[[ $RC -eq 1 && $(aside) -eq 0 && $(<"$FAKE/suspend") == false ]] && databases current'
unset NEVER_STARTS
setup undostop; for db in $DATABASES; do echo old >"$FAKE/dbs/${db}_before_$ID"; done
SCALE_FAILS=frontend answer "$CTX" --undo "$CTX" "$ID"
check "--undo cannot stop a service: nothing moves, services started" eval \
  '[[ $RC -eq 1 && $(aside) -eq 7 ]] && databases current && running'

# --- the script is killed
export KILLED_AT=frontend
setup killed; answer "$CTX" --confirm "$CTX" "$STAMP"
unset KILLED_AT
check "killed while it stops the services: they stay stopped" eval '[[ $RC -ne 0 && $(<"$FAKE/suspend") == true ]] && ! running'
answer "$CTX" --undo "$CTX" "$ID"
check "--undo after that: services started, backups active" eval '[[ $RC -eq 0 ]] && databases current && running'

if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: all tests passed"; else echo "RESULT: FAILED"; exit 1; fi
