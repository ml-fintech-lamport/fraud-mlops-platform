#!/bin/sh
# Usage: k8s/scripts/test-pg-backup.sh
# Offline tests of pg_backup.sh, mostly of what it removes: fake PostgreSQL tools, invented backups in a
# temporary folder. Reaches neither the cluster nor a database. POSIX sh, so that it also runs in the image
# of the CronJob:
#   docker run --rm --network none -v "$PWD/k8s/scripts:/scripts:ro" postgres:17-alpine sh /scripts/test-pg-backup.sh
set -eu
SCRIPT="$(cd "$(dirname "$0")" && pwd)/pg_backup.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
failed=0

mkdir -p "$WORK/bin" "$WORK/artifacts"
echo model >"$WORK/artifacts/model"
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/pg_isready"
printf '#!/bin/sh\necho 1\n' >"$WORK/bin/psql"
# the output file follows -f
cat >"$WORK/bin/pg_dump" <<'FAKE'
#!/bin/sh
[ -z "${DUMP_FAILS:-}" ] || exit 1
while [ "$1" != -f ]; do shift; done
echo dump >"$2"
FAKE
cp "$WORK/bin/pg_dump" "$WORK/bin/pg_dumpall"
chmod +x "$WORK"/bin/*

setup() { BACKUP_DIR="$WORK/$1"; mkdir "$BACKUP_DIR"; }
stamp() { date -u -d "@$(($(date +%s) - $1 * 86400))" +%Y%m%dT%H%M%SZ; } # days ago
backup() { # days ago...: finished backups
  for days in "$@"; do mkdir "$BACKUP_DIR/$(stamp "$days")"; : >"$BACKUP_DIR/$(stamp "$days")/SHA256SUMS"; done
}
run() {
  rc=0
  out="$(PATH="$WORK/bin:$PATH" BACKUP_DIR="$BACKUP_DIR" ARTIFACTS_DIR="$WORK/artifacts" sh "$SCRIPT" 2>&1)" || rc=$?
}
count() { find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -name '????????T??????Z' | wc -l | tr -d ' '; }
has() { for days in "$@"; do ls -d "$BACKUP_DIR/$(stamp "$days" | cut -c1-8)"T* >/dev/null 2>&1 || return 1; done; }
lacks() { for days in "$@"; do ! has "$days" || return 1; done; }
check() { # label condition...
  label="$1"; shift
  if "$@"; then echo "OK    $label"; else echo "FAIL  $label"; echo "$out"; ls "$BACKUP_DIR"; failed=1; fi
}

setup first; run
check "first backup: kept, exit 0" [ "$(count) $rc" = "1 0" ]

setup stopped; backup 40 41 42 43 44; run
check "after a long stop: the old ones stay, there are fewer than 7" [ "$(count) $rc" = "6 0" ]

setup many; backup 30 31 32 33 34 35 36 37 38 39; run
check "only old ones: the new one and the 6 most recent stay" [ "$(count) $rc" = "7 0" ]
check "only old ones: the oldest are the ones removed" has 0 30 31 32 33 34 35
check "only old ones: nothing else stays" lacks 36 37 38 39

setup daily; backup 1 2 3 4 5 6 8 9 10; run
check "one a day: older than 7 days are removed" has 0 1 2 3 4 5 6
check "one a day: 7 stay" [ "$(count) $rc" = "7 0" ]

setup busy; backup 1 2 3 4 5 6; mkdir "$BACKUP_DIR/extra"
for h in 01 02 03 04 05 06; do mkdir "$BACKUP_DIR/$(stamp 3 | cut -c1-8)T${h}0000Z"; done; run
check "more than 7 recent ones: none removed" [ "$(count) $rc" = "13 0" ]
check "a folder with another name is left alone" [ -d "$BACKUP_DIR/extra" ]

setup unfinished; backup 30 31 32 33 34 35 36; mkdir "$BACKUP_DIR/$(stamp 20)" "$BACKUP_DIR/$(stamp 5).partial"; run
check "a folder without checksums does not count, and goes when it is old" has 0 30 31 32 33 34 35
check "a folder without checksums does not count: 7 finished ones stay" [ "$(count) $rc" = "7 0" ]

setup broken; backup 30 31 32 33 34 35 36 37 38; DUMP_FAILS=1; export DUMP_FAILS; run; unset DUMP_FAILS
check "failed backup: nothing removed, error" [ "$(count) $rc" = "9 1" ]

if [ "$failed" -eq 0 ]; then echo "RESULT: all tests passed"; else echo "RESULT: FAILED"; exit 1; fi
