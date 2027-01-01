#!/usr/bin/env bash
# Usage: k8s/scripts/test-backup-export.sh
# Offline tests of backup-export.sh: fake kubectl and docker, invented backups, a throwaway key.
# Reaches neither the cluster nor OneDrive. Needs gpg.
# the conditions given to eval are single-quoted on purpose, and they read RC
# shellcheck disable=SC2016,SC2034
set -euo pipefail
EXPORT="$(cd "$(dirname "$0")" && pwd)/backup-export.sh"
WORK="$(mktemp -d)"
KEYS="$WORK/keys"
trap 'GNUPGHOME="$KEYS" gpgconf --kill all || true; rm -rf -- "${WORK:?}"' EXIT
FAILED=0
A=20270101T020000Z
B=20270102T020000Z

mkdir -p "$WORK/bin"
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
[[ "$1 $2" == "--context k3d-fraud" ]] || { echo "wrong context: $*" >&2; exit 1; }
case "$*" in
  *volumeName*) echo pv-1 ;;
  *nodeAffinity*) echo node-1 ;;
  *path*) echo "$SOURCE" ;;
esac
FAKE
cat >"$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
[ "$1 $2" = "exec node-1" ] || exit 1
shift 2
[ "$1" != "${BROKEN_COMMAND:-none}" ] || { echo cut-short; exit 1; }
exec "$@"
FAKE
cat >"$WORK/bin/cp" <<'FAKE'
#!/usr/bin/env bash
[ -z "${DISK_FULL:-}" ] || { echo half >"${!#}"; exit 1; }
[ -z "${BAD_COPY:-}" ] || { echo other >"${!#}"; exit 0; }
exec /bin/cp "$@"
FAKE
chmod +x "$WORK"/bin/*

mkdir -m 700 "$KEYS"
GNUPGHOME="$KEYS" gpg --batch --quiet --passphrase '' --quick-generate-key throwaway default default never 2>/dev/null
GNUPGHOME="$KEYS" gpg --armor --export throwaway >"$WORK/public.asc"
GNUPGHOME="$KEYS" gpg --batch --armor --export-secret-keys throwaway >"$WORK/private.asc"
GNUPGHOME="$KEYS" gpg --batch --export-secret-keys throwaway >"$WORK/private.gpg"
GNUPGHOME="$KEYS" gpg --batch --quiet --passphrase '' --quick-generate-key other default default never 2>/dev/null
GNUPGHOME="$KEYS" gpg --armor --export other >"$WORK/other.asc"
GNUPGHOME="$KEYS" gpg --armor --export >"$WORK/both.asc"
FPR="$(GNUPGHOME="$KEYS" gpg --with-colons --list-keys throwaway | awk -F: '$1=="fpr" {print $10; exit}')"

setup() { # name: two complete backups and an unfinished one
  export SOURCE="$WORK/$1/source" BACKUP_EXPORT_DIR="$WORK/$1/cloud/fraud-backups" BACKUP_PUBLIC_KEY="$WORK/public.asc"
  export BACKUP_KEY_FPR="$FPR"
  OUT=""
  mkdir -p "$WORK/$1/cloud" "$SOURCE/$A" "$SOURCE/$B" "$SOURCE/20270103T020000Z.partial"
  for stamp in "$A" "$B"; do
    echo "secret-looking content of $stamp" >"$SOURCE/$stamp/auth_db.dump"
    (cd "$SOURCE/$stamp" && sha256sum auth_db.dump >SHA256SUMS)
  done
}
run() { OUT="$(PATH="$WORK/bin:$PATH" "$EXPORT" "$@" 2>&1)" && RC=0 || RC=$?; }
check() { # label condition...
  local label="$1"; shift
  if "$@"; then echo "OK    $label"; else echo "FAIL  $label"; echo "$OUT"; FAILED=1; fi
}
said() { grep -q -- "$1" <<<"$OUT"; }
files() { find "$BACKUP_EXPORT_DIR" -type f 2>/dev/null | wc -l; }
copies() { find "$BACKUP_EXPORT_DIR" -name '*.tar.gpg' 2>/dev/null | wc -l; }
restored() { # stamp: the decrypted archive equals the source
  rm -rf "$WORK/out" && mkdir "$WORK/out"
  GNUPGHOME="$KEYS" gpg --batch --quiet --decrypt "$BACKUP_EXPORT_DIR/$1.tar.gpg" 2>/dev/null | tar -xf - -C "$WORK/out" \
    && diff -r "$SOURCE/$1" "$WORK/out/$1"
}

setup dry; run --check
check "--check: lists two, writes nothing" eval 'said "RESULT: 2 to copy" && [ $(files) -eq 0 ] && [ $RC -eq 0 ]'

setup good; run
check "two backups copied, the unfinished one ignored" eval '[ $(copies) -eq 2 ] && [ $(files) -eq 4 ] && [ $RC -eq 0 ]'
check "decrypted content equals the source" eval 'restored $A && restored $B'
check "nothing readable in the folder" eval '! grep -rq "secret-looking" "$BACKUP_EXPORT_DIR"'
check "checksum files match" eval '(cd "$BACKUP_EXPORT_DIR" && sha256sum --quiet -c ./*.sha256)'
check "says that the upload is not checked" said "UPLOADED"
before="$(sha256sum "$BACKUP_EXPORT_DIR"/*)"; run
check "second run: nothing rewritten" eval 'said "0 copied, 2 already there" && [ "$before" = "$(sha256sum "$BACKUP_EXPORT_DIR"/*)" ]'
rm -rf "${SOURCE:?}/$A"; run
check "a backup removed at the source stays in the folder" eval '[ $(copies) -eq 2 ] && [ $RC -eq 0 ]'

setup damaged; echo changed >"$SOURCE/$A/auth_db.dump"; run
check "damaged source: refused" eval 'said "checksums do not match" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'

setup cut; BROKEN_COMMAND=tar run
check "interrupted reading: no copy kept" eval 'said "encryption failed" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'

setup full; DISK_FULL=1 run
check "disk full: error, no partial file left" eval 'said "disk full" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'
run
check "after a failure, the next run catches up" eval '[ $(copies) -eq 2 ] && [ $RC -eq 0 ]'

setup corrupt; BAD_COPY=1 run
check "copy that differs: error, no file left" eval 'said "differs" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'

setup private; BACKUP_PUBLIC_KEY="$WORK/private.asc" run
check "private key given by mistake: refused" eval 'said "PRIVATE key" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'

setup binary; BACKUP_PUBLIC_KEY="$WORK/private.gpg" run
check "private key in binary form: refused" eval 'said "PRIVATE key" && [[ $(files) -eq 0 && $RC -eq 1 ]]'

setup replaced; BACKUP_PUBLIC_KEY="$WORK/other.asc" run
check "public key replaced: refused" eval 'said "expected $FPR" && [[ $(files) -eq 0 && $RC -eq 1 ]]'

setup several; BACKUP_PUBLIC_KEY="$WORK/both.asc" run
check "several keys in the file: refused" eval 'said "not one OpenPGP" && [[ $(files) -eq 0 && $RC -eq 1 ]]'

# the script in a tree of its own, so that the result does not depend on the fingerprint of this repository
setup pinned; unset BACKUP_KEY_FPR
mkdir -p "$WORK/tree/k8s/scripts" "$WORK/tree/k8s/backup"; /bin/cp "$EXPORT" "$WORK/tree/k8s/scripts/"
REAL="$EXPORT"; EXPORT="$WORK/tree/k8s/scripts/backup-export.sh"; run
check "no pinned fingerprint: refused" eval 'said "no expected fingerprint" && [[ $(files) -eq 0 && $RC -eq 1 ]]'
echo "$FPR" >"$WORK/tree/k8s/backup/export-key.fpr"; run
check "fingerprint read from the repository: copied" eval '[[ $(copies) -eq 2 && $RC -eq 0 ]]'
EXPORT="$REAL"

setup nokey; BACKUP_PUBLIC_KEY="$WORK/absent.asc" run
check "no public key: refused" eval 'said "no public key" && [ $RC -eq 1 ]'

setup badkey; echo garbage >"$WORK/garbage.asc"; BACKUP_PUBLIC_KEY="$WORK/garbage.asc" run
check "invalid public key: refused" eval 'said "not one OpenPGP public key" && [ $(files) -eq 0 ] && [ $RC -eq 1 ]'

setup nocloud; rmdir "$WORK/nocloud/cloud"; run
check "OneDrive folder missing: refused, not created" eval 'said "does not exist" && [ ! -d "$WORK/nocloud/cloud" ]'

if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: all tests passed"; else echo "RESULT: FAILED"; exit 1; fi
