#!/usr/bin/env bash
# Proves that an exported copy can be decrypted and restored, without the cluster and without its Secrets.
#
# Usage: k8s/scripts/backup-export-test.sh <stamp>.tar.gpg PRIVATE_KEY_FILE
#
# Run it yourself, in your own terminal: gpg asks for the passphrase. The private key is imported into
# memory (/dev/shm) and removed at the end; the decrypted data only exists in the memory of a throwaway
# container that has no network. PRIVATE_KEY_FILE itself is left where it is.
set -euo pipefail
cd "$(dirname "$0")/../.."
IMAGE=postgres:17-alpine # same version as the cluster
[[ $# -eq 2 ]] || { echo "usage: $0 <stamp>.tar.gpg PRIVATE_KEY_FILE" >&2; exit 2; }
FILE="$1" KEY="$2"
fail() { echo "FAIL  $*" >&2; exit 1; }
[[ -f "$FILE" ]] || fail "$FILE not found"
[[ -f "$KEY" ]] || fail "$KEY not found"
grep -q 'BEGIN PGP PRIVATE KEY' "$KEY" || fail "$KEY is not an armored private key"

if [[ -f "$FILE.sha256" ]]; then
  [[ "$(sha256sum <"$FILE" | cut -d' ' -f1)" == "$(cut -d' ' -f1 "$FILE.sha256")" ]] || fail "$FILE is damaged"
  echo "OK    the file is the one that was written"
fi
# before the pipeline: a download must not hide the passphrase prompt
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null || fail "cannot pull $IMAGE"

umask 077
GNUPGHOME="$(mktemp -d /dev/shm/fraud-restore.XXXXXX)"
export GNUPGHOME
trap 'gpgconf --kill all || true; rm -rf -- "${GNUPGHOME:?}"' EXIT
GPG_TTY="$(tty || true)"
export GPG_TTY
gpg --batch --quiet --import "$KEY" || fail "cannot import $KEY"

# The roles get random passwords here: a restore must not depend on the Secrets of a lost machine.
# shellcheck disable=SC2016 # expanded by the shell of the container
inside='
set -eu
umask 077
tar -xf - -C /backups
for name in AUTH_DB CUSTOMER_DB TRANSACTION_DB RISK_DB AUDIT_OWNER AUDIT_DB NOTIFICATION_DB BACKUP_DB MLFLOW_DB; do
  export "${name}_PASSWORD=$(od -An -N24 -tx1 /dev/urandom | tr -d " \n")"
done
exec sh /scripts/pg_restore_test.sh'
gpg --quiet --decrypt "$FILE" \
  | docker run --rm -i --network none --read-only --user 70:70 --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /backups:uid=70,gid=70,mode=700 --tmpfs /work:uid=70,gid=70,mode=700 --tmpfs /tmp \
    -v "$PWD/k8s/scripts/pg_restore_test.sh:/scripts/pg_restore_test.sh:ro" \
    --entrypoint sh "$IMAGE" -c "$inside" \
  || fail "this copy was NOT restored"
echo "RESULT: $(basename "$FILE") was decrypted and restored"
