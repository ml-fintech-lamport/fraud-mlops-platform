#!/bin/sh
# Runs inside the pg-backup pod. Dumps the roles (without passwords) and every database, copies the
# MLflow artifacts, and removes backups older than BACKUP_RETENTION_DAYS (7), but never the 7 most recent
# ones: after a long stop, old backups may be the only good ones. POSIX sh (alpine image).
# Environment: PGHOST PGUSER PGPASSWORD; BACKUP_DIR, ARTIFACTS_DIR and BACKUP_RETENTION_DAYS are optional.
set -eu
umask 077
BACKUP_DIR="${BACKUP_DIR:-/backups}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-/mlartifacts}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-7}"
KEEP=7 # finished backups that are never removed, whatever their age; not a setting on purpose
DATABASES="auth_db customer_db transaction_db risk_db audit_db notification_db mlflow"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
work="$BACKUP_DIR/$stamp.partial"
rm -rf "${BACKUP_DIR:?}"/*.partial # leftovers of an interrupted run
mkdir -p "$work"

# "database table rows" for every table: audit_db and risk_db cannot be rebuilt from anywhere else
count_rows() {
  for db in audit_db risk_db; do
    psql -d "$db" -AtX -v ON_ERROR_STOP=1 -c "select tablename from pg_tables where schemaname = 'public' order by 1" |
      while read -r table; do
        echo "$db $table $(psql -d "$db" -AtX -v ON_ERROR_STOP=1 -c "select count(*) from public.\"$table\"")"
      done
  done
}

# a new pod is refused until the NetworkPolicies know its address: wait for the server
tries=0
until pg_isready -q -t 2; do
  tries=$((tries + 1))
  [ "$tries" -lt 30 ] || { echo "FAIL  PostgreSQL not reachable"; exit 1; }
  sleep 2
done

pg_dumpall --globals-only --no-role-passwords -f "$work/globals.sql"
count_rows >"$work/rows.before"
for db in $DATABASES; do
  pg_dump -Fc -f "$work/$db.dump" "$db"
  tables="$(psql -d "$db" -AtX -v ON_ERROR_STOP=1 -c "select count(*) from pg_tables where schemaname = 'public'")"
  echo "$db $tables" >>"$work/tables.txt"
  echo "OK    $db ($tables tables)"
done
count_rows >"$work/rows.after"
# after the mlflow dump: artifacts are written once, so the copy covers every run of the dump
tar -czf "$work/mlartifacts.tar.gz" -C "$ARTIFACTS_DIR" .
find "$ARTIFACTS_DIR" -type f | wc -l | tr -d ' ' >"$work/artifacts.count"
(cd "$work" && sha256sum globals.sql ./*.dump mlartifacts.tar.gz tables.txt rows.before rows.after artifacts.count >SHA256SUMS)
mv "$work" "$BACKUP_DIR/$stamp"
echo "OK    backup $stamp ($(du -sh "$BACKUP_DIR/$stamp" | cut -f1))"

# names are UTC timestamps, so comparing them as text compares their age
cutoff="$(date -u -d "@$(($(date +%s) - RETENTION_DAYS * 86400))" +%Y%m%dT%H%M%SZ)"
kept=0
find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '????????T??????Z' | sort -r | while read -r old; do
  name="$(basename "$old")"
  # newest first; only a finished backup counts, and SHA256SUMS is the last file it gets
  if [ "$kept" -lt "$KEEP" ] && [ -f "$old/SHA256SUMS" ]; then
    kept=$((kept + 1))
    continue
  fi
  if [ "$(printf '%s\n%s\n' "$name" "$cutoff" | sort | head -n 1)" = "$name" ]; then
    rm -rf "${BACKUP_DIR:?}/${name:?}"
    echo "removed $name (older than $RETENTION_DAYS days)"
  fi
done
